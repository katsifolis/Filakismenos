package lifter

import (
	"fmt"
	"math/bits"
	"regexp"
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"

	"golang.org/x/arch/x86/x86asm"
)

// liftOne lifts one instruction at 0x1000 with flags live and returns its lowering.
// (Upstream's disasm.Instruction has Address and Inst; the length comes from the decoded Inst.)
func liftOne(t *testing.T, l *Arm64Lifter, code []byte) string {
	t.Helper()
	inst, err := x86asm.Decode(code, 64)
	if err != nil {
		t.Fatalf("decode %x: %v", code, err)
	}
	di := disasm.Instruction{Address: 0x1000, Inst: inst}
	out, err := l.LiftInstructionToBuf(di, 0x1000+uint64(inst.Len), nil, nil)
	if err != nil {
		t.Fatalf("lift %x: %v", code, err)
	}
	return strings.Join(out, "\n")
}

var (
	// An LSE atomic with acquire and release semantics.
	lseAtomicRe = regexp.MustCompile(`(?m)^\s+(ldaddal|ldclral|ldeoral|ldsetal|swpal|casal|caspal)[bh]? `)
	// An exclusive loop: LDAXR ... STLXR, then DMB ISH.
	exclusiveFencedRe = regexp.MustCompile(`(?s)ldaxr[bhp]?\s.*stlxr[bhp]?\s.*\n\s+dmb ish`)
	// A plain (non-atomic) access to guest memory.
	plainGuestAccessRe = regexp.MustCompile(`(?m)^\s+(ldr|str)[bh]?\s+[wx]\d+, \[x28, x1[67]\]`)
	// An LSE atomic whose destination is the zero register: it has no acquire semantics.
	lseZeroDestRe = regexp.MustCompile(`(?m)^\s+(ld[a-z]+al|swpal)[bh]? [wx]\d+, [wx]zr,`)
)

// LOCK-prefixed read-modify-write instructions and XCHG with a memory operand (implicitly
// locked) are atomic and full barriers on x86. They were lowered as plain load/op/store
// (LOCK ADD/SUB/INC/DEC/OR/BTS: lost updates between guest threads; a reader count of TLOU's
// job system underflowed) or as exclusive loops without a barrier (XADD/CMPXCHG/XCHG).
func TestLockFullBarrier(t *testing.T) {
	cases := []struct {
		name string
		code []byte
	}{
		{"lock add [rdi],eax", []byte{0xf0, 0x01, 0x07}},
		{"lock xadd [rdi],eax", []byte{0xf0, 0x0f, 0xc1, 0x07}},
		{"lock cmpxchg [rdi],ecx", []byte{0xf0, 0x0f, 0xb1, 0x0f}},
		{"xchg [rdi],eax", []byte{0x87, 0x07}},
		{"lock inc dword [rdi]", []byte{0xf0, 0xff, 0x07}},
		{"lock or [rdi],eax", []byte{0xf0, 0x09, 0x07}},
		{"lock bts dword [rdi],eax", []byte{0xf0, 0x0f, 0xab, 0x07}},
		// the other LOCK forms
		{"lock sub [rdi],rax", []byte{0xf0, 0x48, 0x29, 0x07}},
		{"lock and byte [rdi],al", []byte{0xf0, 0x20, 0x07}},
		{"lock xor word [rdi],ax", []byte{0x66, 0xf0, 0x31, 0x07}},
		{"lock dec qword [rdi+8]", []byte{0xf0, 0x48, 0xff, 0x4f, 0x08}},
		{"lock add dword [rdi],0x10", []byte{0xf0, 0x83, 0x07, 0x10}},
		{"lock not dword [rdi]", []byte{0xf0, 0xf7, 0x17}},
		{"lock neg dword [rdi]", []byte{0xf0, 0xf7, 0x1f}},
		{"lock adc [rdi],eax", []byte{0xf0, 0x11, 0x07}},
		{"lock sbb byte [rdi],ah", []byte{0xf0, 0x18, 0x27}},
		{"lock btr qword [rdi],5", []byte{0xf0, 0x48, 0x0f, 0xba, 0x37, 0x05}},
		{"lock btc word [rdi],ax", []byte{0x66, 0xf0, 0x0f, 0xbb, 0x07}},
		{"lock xadd byte [rdi],ah", []byte{0xf0, 0x0f, 0xc0, 0x27}},
		{"lock cmpxchg byte [rdi],dl", []byte{0xf0, 0x0f, 0xb0, 0x17}},
		{"xchg qword [rdi],rsi", []byte{0x48, 0x87, 0x37}},
		{"lock cmpxchg16b [rdi]", []byte{0xf0, 0x48, 0x0f, 0xc7, 0x0f}},
		{"lock cmpxchg8b [rdi]", []byte{0xf0, 0x0f, 0xc7, 0x0f}},
	}
	l := NewArm64Lifter(map[uint64]bool{0x1000: true})
	for _, c := range cases {
		got := liftOne(t, l, c.code)
		if !lseAtomicRe.MatchString(got) && !exclusiveFencedRe.MatchString(got) {
			t.Errorf("%s: not an acquire+release LSE atomic or a fenced exclusive loop:\n%s", c.name, got)
		}
		if plainGuestAccessRe.MatchString(got) {
			t.Errorf("%s: plain guest memory access:\n%s", c.name, got)
		}
		if lseZeroDestRe.MatchString(got) {
			t.Errorf("%s: LSE atomic with a zero destination (no acquire):\n%s", c.name, got)
		}
		if strings.Contains(got, "cas") && !strings.Contains(got, "dmb ish") {
			t.Errorf("%s: a failed compare-and-swap must still be a full barrier:\n%s", c.name, got)
		}
	}
	// A VEX instruction whose second prefix byte x86asm records as LOCK is not locked.
	if got := liftOne(t, l, []byte{0xc5, 0xf0, 0x57, 0xc9}); lseAtomicRe.MatchString(got) || strings.Contains(got, "ldaxr") {
		t.Errorf("vxorps xmm1,xmm1,xmm1 lifted as an atomic:\n%s", got)
	}
}

// CMPXCHG8B/CMPXCHG16B change only ZF. CMPXCHG16B set the whole NZCV (CMP XZR, XZR) and so lost
// CF/SF/OF and the tracked carry sense; CMPXCHG8B was not lowered at all.
func TestCmpxchgWideOnlyZF(t *testing.T) {
	for _, c := range []struct{ name, hex string }{
		{"lock cmpxchg16b [rdi]", "f0480fc70f"},
		{"lock cmpxchg8b [rdi]", "f00fc70f"},
	} {
		// add rax, rbx first: CF is held in the carryAdd sense and must survive.
		l := liftBlock(t, "4801d8", c.hex)
		requireInOrder(t, c.name, l[1], "mrs x5, nzcv", "cset x6, eq", "bfi x5, x6, #30, #1", "msr nzcv, x5")
		forbid(t, c.name, l[1], "cmp xzr, xzr", "cmp x2, #0")
		if got := strings.Join(l[1], "\n"); strings.Contains(got, "UNSUPPORTED") {
			t.Errorf("%s: not lowered:\n%s", c.name, got)
		}
	}
	l := liftBlock(t, "4801d8", "f0480fc70f", "0f92c0") // ...; setb al reads CF of the ADD
	requireInOrder(t, "setb after cmpxchg16b", l[2], "cset w16, cs")
}

// x86 TSO: non-stack guest memory accesses are acquire loads and release stores; stack and
// frame accesses and vector accesses stay plain.
func TestTsoOrdering(t *testing.T) {
	cases := []struct {
		name    string
		code    []byte
		want    []string // substrings that must appear
		wantNot []string // substrings that must not appear
	}{
		{"load [rdi] is acquire", []byte{0x8b, 0x07}, []string{"ldapr w19, ["}, nil},                       // mov eax,[rdi]
		{"store [rdi] is release", []byte{0x89, 0x07}, []string{"stlr w19, ["}, nil},                       // mov [rdi],eax
		{"64-bit load [rsi+8] is acquire", []byte{0x48, 0x8b, 0x46, 0x08}, []string{"ldapur x19, ["}, nil}, // mov rax,[rsi+8]
		{"byte store [rdi] is release", []byte{0x88, 0x07}, []string{"stlrb w"}, nil},                      // mov [rdi],al
		{"word load [rdi] is acquire", []byte{0x66, 0x8b, 0x07}, []string{"ldaprh w"}, nil},                // mov ax,[rdi]
		{"rmw add [rdi],eax", []byte{0x01, 0x07}, []string{"ldapr w", "stlr w"}, nil},                      // add [rdi],eax
		{"stack load [rsp+8] stays plain", []byte{0x8b, 0x44, 0x24, 0x08}, nil, []string{"ldapr", "ldar"}}, // mov eax,[rsp+8]
		{"frame store [rbp-4] stays plain", []byte{0x89, 0x45, 0xfc}, nil, []string{"stlr"}},               // mov [rbp-4],eax
		{"movups load stays plain", []byte{0x0f, 0x10, 0x07}, nil, []string{"ldapr", "ldar"}},              // movups xmm0,[rdi]
	}
	l := NewArm64Lifter(map[uint64]bool{0x1000: true})
	for _, c := range cases {
		got := liftOne(t, l, c.code)
		for _, w := range c.want {
			if !strings.Contains(got, w) {
				t.Errorf("%s: want %q in\n%s", c.name, w, got)
			}
		}
		for _, w := range c.wantNot {
			if strings.Contains(got, w) {
				t.Errorf("%s: did not want %q in\n%s", c.name, w, got)
			}
		}
	}
	l.SetTSO(false)
	if got := liftOne(t, l, []byte{0x8b, 0x07}); strings.Contains(got, "ldapr") {
		t.Errorf("TSO off: want plain load, got\n%s", got)
	}
}

// LDAPR/STLR and LDAPUR/STLUR fault on an access that crosses a 16-byte boundary (also with
// FEAT_LSE2): a misaligned 2-8 byte access takes a path that uses the plain access with a fence if
// it crosses one; byte accesses need no check.
func TestTsoSplitAccess(t *testing.T) {
	l := liftBlock(t, "8b07") // mov eax, [rdi]
	requireInOrder(t, "load", l[0], "add x16, x28, x24", "and x7, x16, #3", "cbz x7, L_tso_ok_...",
		"and x7, x16, #15", "sub x7, x7, #12", "tbnz x7, #63, L_tso_ok_...", "ldr w19, [x16]", "dmb ishld",
		"b L_tso_done_...", "L_tso_ok_...", "ldapr w19, [x16]", "L_tso_done_...")
	l = liftBlock(t, "48897ef8") // mov [rsi-8], rdi
	requireInOrder(t, "store", l[0], "add x16, x28, x23", "and x7, x16, #7", "cbz x7, L_tso_ok_...",
		"sub x7, x16, #8", "and x7, x7, #15", "sub x7, x7, #8", "tbnz x7, #63, L_tso_ok_...", "dmb ish",
		"stur x24, [x16, #-8]", "b L_tso_done_...", "L_tso_ok_...", "stlur x24, [x16, #-8]")
	l = liftBlock(t, "884705") // mov [rdi+5], al
	forbid(t, "byte store", l[0], "cbz ...", "and ...", "dmb ish")
	requireInOrder(t, "byte store", l[0], "add x16, x28, x24", "stlurb w19, [x16, #5]")
}

// Where a displacement goes and which operands keep the general form of orderedAccess.
func TestTsoHostAddress(t *testing.T) {
	cases := []struct {
		name string
		code string
		want []string
	}{
		{"multiple of the size", "8b47fc", []string{"add x16, x28, x24", "and x7, x16, #3", "ldapur w19, [x16, #-4]"}},                   // mov eax, [rdi-4]
		{"not a multiple", "8b4702", []string{"add x16, x24, #2", "add x16, x28, x16", "and x7, x16, #3", "ldapr w19, [x16]"}},           // mov eax, [rdi+2]
		{"out of range", "8b8700010000", []string{"add x16, x24, #256", "add x16, x28, x16", "ldapr w19, [x16]"}},                        // mov eax, [rdi+0x100]
		{"index", "488b44cf10", []string{"add x16, x24, x21, lsl #3", "add x16, x28, x16", "and x7, x16, #7", "ldapur x19, [x16, #16]"}}, // mov rax, [rdi+rcx*8+0x10]
		{"sign extension", "480fbf4706", []string{"add x16, x28, x24", "and x7, x16, #1", "ldapursh x19, [x16, #6]"}},                    // movsx rax, word [rdi+6]
		{"fs", "64488b4708", []string{"add x16, x16, x27", "add x7, x16, #7", "ldapr x19, [x7]"}},                                        // mov rax, fs:[rdi+8]
	}
	for _, c := range cases {
		requireInOrder(t, c.name, liftBlock(t, c.code)[0], c.want...)
	}

	// A read-modify-write checks once: the store reuses the load's answer.
	l := liftBlock(t, "48015708") // add [rdi+8], rdx
	requireInOrder(t, "rmw", l[0], "and x7, x16, #7", "cbz x7, L_tso_ok_...", "ldapur x17, [x16, #8]",
		"cbz x7, L_tso_ok_...", "tbnz x7, #63, L_tso_ok_...", "dmb ish", "stlur x17, [x16, #8]")
	if n := strings.Count(strings.Join(l[0], "\n"), "and x7, x16, #7"); n != 1 {
		t.Errorf("rmw: %d alignment checks, want 1:\n%s", n, strings.Join(l[0], "\n"))
	}
}

// The slow path's arithmetic for every misaligned position: negative within the granule, positive
// over its end, never 0 (which would stand for an aligned address at the instruction's next access).
func TestTsoSlowPathDecision(t *testing.T) {
	for _, z := range []int{2, 4, 8} {
		for pos := 0; pos < 16; pos++ {
			if pos%z == 0 {
				continue
			}
			if d := pos - (16 - z); d == 0 || (d > 0) != (pos+z > 16) {
				t.Errorf("size %d at %d: %d", z, pos, d)
			}
		}
	}
}

// foldOrdered depends on knowing what a line does to the address register.
func TestAddressRegisterLines(t *testing.T) {
	for _, c := range []struct {
		code              string
		names, overwrites bool
	}{
		{"add x16, x19, x17", true, true},
		{"mov w16, w17", true, true},
		{"add x16, x16, #8", true, false},
		{"movk x16, #1, lsl #16", true, false},
		{"bfi x16, x17, #0, #8", true, false},
		{"cmp x16, x17", true, false},
		{"stp x16, x17, [x28, x26]", true, false},
		{"ldr q0, [x28, x16]", true, false},
		{"add x17, x19, w16, uxtw", true, false},
		{"add x1, x160, x17", false, false},
		{"b.ne L_x16_done", false, false},
	} {
		if n, o := namesReg(c.code, "x16"), overwritesReg(c.code, "x16"); n != c.names || o != c.overwrites {
			t.Errorf("%q: names %v overwrites %v, want %v %v", c.code, n, o, c.names, c.overwrites)
		}
	}
	for code, want := range map[string]bool{"b L_1": true, "b.eq L_1": true, "cbz x0, L_1": true, "bl _f": true, "blr x9": true,
		"bfi x0, x1, #0, #8": false, "bic x0, x1, x2": false, "ldr x0, [x28, x16]": false, "brk #0": true} {
		if got := isBranch(code); got != want {
			t.Errorf("isBranch(%q) = %v", code, got)
		}
	}
}

// The address of a RIP-relative operand is known when lifting, and with it whether the access
// crosses a 16-byte boundary: only the form that applies is emitted, without the check.
func TestTsoConstantAddress(t *testing.T) {
	cases := []struct {
		name string
		code string // lifted at 0x1000
		disp uint32 // replaces the last four bytes
		want []string
	}{
		// mov eax, [rip+d], 6 bytes long: the operand is at 0x1006+d.
		{"last dword of a granule", "8b0500000000", 0x20006, []string{"add x7, x28, x16", "ldapr w19, [x7]"}},
		{"dword over the boundary", "8b0500000000", 0x20007, []string{"ldr w19, [x28, x16]", "dmb ishld"}},
		// mov rax, [rip+d], 7 bytes long.
		{"last qword of a granule", "488b0500000000", 0x20001, []string{"add x7, x28, x16", "ldapr x19, [x7]"}},
		{"qword over the boundary", "488b0500000000", 0x20002, []string{"ldr x19, [x28, x16]", "dmb ishld"}},
		// mov [rip+d], rdi and mov [rip+d], di, 7 bytes long.
		{"qword store", "48893d00000000", 0x20001, []string{"add x7, x28, x16", "stlr x24, [x7]"}},
		{"qword store over the boundary", "48893d00000000", 0x20008, []string{"dmb ish", "str x24, [x28, x16]"}},
		{"word store over the boundary", "66893d00000000", 0x20008, []string{"dmb ish", "strh w24, [x28, x16]"}},
	}
	for _, c := range cases {
		code := c.code[:len(c.code)-8] + fmt.Sprintf("%08x", bits.ReverseBytes32(c.disp))
		l := liftBlock(t, code)
		requireInOrder(t, c.name, l[0], c.want...)
		forbid(t, c.name, l[0], "tbz ...", "b ...")
		split := strings.HasPrefix(c.want[1], "dmb") || strings.HasPrefix(c.want[0], "dmb")
		if text := strings.Join(l[0], "\n"); split == strings.Contains(text, "[x7]") {
			t.Errorf("%s: both or neither form in\n%s", c.name, text)
		}
	}
}

// constReg must forget x16 as soon as a line may have changed it.
func TestConstReg(t *testing.T) {
	load := []string{"    movz x16, #0x9c08, lsl #0", "    movk x16, #0x598, lsl #16"}
	cases := []struct {
		name  string
		lines []string
		known bool
	}{
		{"constant", nil, true},
		{"used as an address", []string{"    ldr w17, [x28, x16]", "    str w17, [x28, x16]"}, true},
		{"unrelated line", []string{"    add w17, w17, #1 // x16"}, true},
		{"overwritten by a load", []string{"    ldr x16, [x28, x16]"}, false},
		{"overwritten by a narrow load", []string{"    ldrh w16, [x28, x16]"}, false},
		{"advanced", []string{"    add x16, x16, #8"}, false},
		{"narrow write", []string{"    mov w16, w17"}, false},
		{"label", []string{"L_loop_1:"}, false},
		{"unshifted constant", []string{"    movz x16, #0x10"}, false},
		{"MOVK alone", []string{"    mov x16, x25", "    movk x16, #0x1, lsl #16"}, false},
	}
	for _, c := range cases {
		var r constReg
		for _, ln := range append(append([]string{}, load...), c.lines...) {
			r.step(ln)
		}
		if r.known != c.known || c.known && r.value != 0x5989c08 {
			t.Errorf("%s: got %#x known %v, want known %v", c.name, r.value, r.known, c.known)
		}
	}
}

// isBitmaskImm against the definition: every pattern of every element size, and nothing else.
func TestBitmaskImm(t *testing.T) {
	valid := map[uint64]bool{}
	for n := 2; n <= 64; n *= 2 {
		for ones := 1; ones < n; ones++ {
			for rot := 0; rot < n; rot++ {
				var v uint64
				for i := 0; i < 64; i++ {
					if (i%n+rot)%n < ones {
						v |= 1 << i
					}
				}
				valid[v] = true
			}
		}
	}
	if len(valid) != 5334 {
		t.Fatalf("%d patterns, want 5334", len(valid))
	}
	for v := range valid {
		if !isBitmaskImm(v, 8) {
			t.Errorf("%#x rejected", v)
		}
		for i := 0; i < 64; i++ {
			if w := v ^ 1<<i; isBitmaskImm(w, 8) != valid[w] {
				t.Errorf("%#x: %v", w, !valid[w])
			}
		}
	}
	for v := uint64(0); v < 1<<20; v++ {
		for _, w := range []uint64{v, v << 12, ^v & 0xffffffff} {
			if isBitmaskImm(w, 4) != valid[w|w<<32] {
				t.Errorf("32-bit %#x: %v", w, !valid[w|w<<32])
			}
		}
	}
}
