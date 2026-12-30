package lifter

import (
	"math/bits"
	"strconv"
	"strings"

	"ps4-recomp/pkg/disasm"
)

// Host addresses shared by the instructions of a basic block.
//
// Every lowering computes the address of its memory operand on its own. FinishBlock keeps the host
// addresses it computes in registers of x1-x6, which are free between instructions, and lets the
// later accesses of the block use them with a displacement:
//
//	mov eax, [r14+0x24]    add  x1, x28, x14          vmovups y0, [r14+0x190]
//	mov ecx, [r14+0x48]    and  x7, x1, #3            ldp  q0, q16, [x1, #400]
//	                       cbnz x7, slow1
//	                       ldapur w19, [x1, #36]
//	                       cbnz x7, slow2
//	                       ldapur w21, [x1, #72]
//
// It follows the value of every general register through the straight-line code as a linear form:
// (memory base or not) + a symbol + a constant, modulo 2^64. A symbol stands for a value that was
// in a register at the start of the run or was loaded or computed in a way not followed; it never
// changes, so an address stays valid when the guest register it came from is overwritten. An
// access uses a register only if the form of that register plus the displacement is the form of
// the address, so it accesses the same address as before.
//
// Accesses are neither removed nor moved, and flags are not touched: only instructions that compute
// a scratch register nobody reads any more go away. Two plain accesses that end up next to each
// other become LDP/STP; plain accesses (stack, vector) have no order between them.
//
// A run is a stretch of instructions whose lowerings contain no label, branch or call; the scratch
// registers hold nothing between instructions, so a run starts and ends with none in use. The other
// instructions keep the form of applyTSO.

// Lowered is one x86 instruction of a basic block. Lines is its plain lowering (LowerInstruction)
// until FinishBlock puts in the final code. Raw lines stay as they are.
type Lowered struct {
	Inst   disasm.Instruction
	NextPC uint64
	Lines  []string
	Raw    bool
}

// FinishBlock turns the plain lowerings of the consecutive instructions of one basic block into
// their final code: accesses ordered as x86 orders them, addresses shared.
func (l *Arm64Lifter) FinishBlock(b []Lowered) {
	r := &l.run
	for i := 0; i < len(b); {
		r.reset()
		n := 0
		for i+n < len(b) && r.add(l, &b[i+n]) {
			n++
		}
		if n > 0 {
			r.share(l, b[i:i+n])
			i += n
			continue
		}
		if !b[i].Raw && !l.noTSO {
			b[i].Lines = l.applyTSO(b[i].Inst, b[i].NextPC, b[i].Lines, 0)
		}
		i++
	}
}

const (
	scratchRegs = uint32(0x300ff) // x0-x7, x16, x17
	hostRegs    = uint32(0x7e)    // x1-x6 hold shared addresses
	addrReach   = int64(255)      // LDAPUR, LDUR
	noReg       = 31              // xzr, sp
	baseReg     = 28              // the memory base
	allGuest    = ^scratchRegs & 0x7fffffff
)

// linear is the value of a register: x28 if host, plus the symbol sym, plus off. Symbol 0 is 0.
type linear struct {
	host bool
	sym  int32
	off  uint64
}

type accessKind uint8

const (
	accNone    accessKind = iota
	accPlain              // LDR/STR of any size: LDUR or scaled displacement
	accOrdered            // LDAPUR/STLUR
	accExact              // the address register only
	accPair               // LDP/STP
)

// armLine is one instruction of a lowering.
type armLine struct {
	text       string // with the indentation, without comment
	op         string
	args       []string // operands, a bracketed address as one
	defs, uses uint32   // general registers
	pure       bool     // computes a register from registers, no other effect
	acc        accessKind
	size       int    // of the access (of one register for a pair)
	aligned    bool   // the address is a multiple of size
	addr       linear // host address of the access
	x86        int    // index of the x86 instruction in the run
	syms       int32  // the symbols in use before it
	direct     int    // guest register that holds the guest address, -1: none
	// the rewritten form
	base  int // address register, -1: as in text
	disp  int64
	extra []string // more code of an ordered access: text is only its first line
}

type compositeKey struct {
	a, b  int32
	shift uint8
}

// blockRun is the state of FinishBlock for one run.
type blockRun struct {
	in, out []armLine
	val     [32]linear
	syms    int32 // number of symbols; those from newSym on belong to lines that share adds
	comp    map[compositeKey]int32
	compOf  map[int32]compositeKey
	uses    map[int32][]int // indices of the accesses by symbol
	head    []string        // the comment of each x86 instruction
	// status: register reg is 0 exactly if the host address sym+off is a multiple of size
	status []alignStatus
}

type alignStatus struct {
	reg  int
	addr linear
	size int
	last linear // the address the slow path has put the granule test of into reg
}

const newSym = 1 << 24

func (r *blockRun) reset() {
	r.in, r.out, r.head, r.status = r.in[:0], r.out[:0], r.head[:0], r.status[:0]
	r.syms = 0
	if r.comp == nil {
		r.comp, r.compOf, r.uses = map[compositeKey]int32{}, map[int32]compositeKey{}, map[int32][]int{}
	}
	clear(r.comp)
	clear(r.compOf)
	clear(r.uses)
	for i := range r.val {
		r.val[i] = r.fresh()
	}
	r.val[baseReg] = linear{host: true}
}

func (r *blockRun) fresh() linear {
	r.syms++
	return linear{sym: r.syms}
}

// add parses the lowering of one more instruction. False, and nothing changed, if it is not
// straight-line code or leaves no register for the alignment test.
func (r *blockRun) add(l *Arm64Lifter, in *Lowered) bool {
	if in.Raw || len(in.Lines) == 0 || !strings.HasPrefix(in.Lines[0], "    // ") {
		return false
	}
	start := len(r.in)
	ordered := !l.noTSO && tsoApplies(in.Inst) && !deadCompare(in.Inst)
	named := uint32(0)
	for _, ln := range in.Lines[1:] {
		a, ok := parseArmLine(ln)
		if !ok {
			r.in = r.in[:start]
			return false
		}
		if a.op == "" {
			continue
		}
		a.x86 = len(r.head)
		if ordered && a.acc == accPlain {
			if s, ok := parseScalarAccess(ln); ok && s.addr != "x26" {
				a.acc, a.aligned = accOrdered, in.Inst.StackAligned
			}
		}
		named |= a.defs | a.uses
		r.in = append(r.in, a)
	}
	if bits.OnesCount32(hostRegs&^named) < 3 { // two addresses and the alignment test
		r.in = r.in[:start]
		return false
	}
	r.head = append(r.head, in.Lines[0])
	return true
}

// share rewrites the run b, whose lowerings add has parsed.
func (r *blockRun) share(l *Arm64Lifter, b []Lowered) {
	// 1. The addresses of all accesses, from the values of the registers in the plain lowerings.
	named := make([]uint32, len(b)) // the scratch registers each instruction names
	start := r.val
	for i := range r.in {
		a := &r.in[i]
		named[a.x86] |= (a.defs | a.uses) & scratchRegs
		a.syms = r.syms
		if a.acc != accNone {
			a.addr = r.address(a)
			if !a.addr.host {
				if a.acc == accOrdered {
					panic("lifter: address of an ordered access not understood: " + a.text)
				}
				a.acc = accNone
			} else if a.acc != accExact {
				r.uses[a.addr.sym] = append(r.uses[a.addr.sym], i)
			}
			a.direct = -1
			for n := 0; n < 27 && a.acc == accPlain; n++ {
				if allGuest>>n&1 != 0 && r.val[n] == (linear{false, a.addr.sym, a.addr.off}) {
					a.direct = n
				}
			}
		}
		r.step(a)
	}
	if len(r.uses) == 0 {
		r.finish(b)
		return
	}
	// 2. The same walk, with the shared registers. Symbols are numbered in the same order.
	r.val = start
	added := int32(newSym)
	for i := range r.in {
		a := r.in[i]
		r.syms = added
		if a.acc != accNone {
			r.place(l, &a, i, named)
		}
		added, r.syms = r.syms, a.syms
		r.append(a)
	}
	r.finish(b)
}

// append adds a line to the output and follows its effect.
func (r *blockRun) append(a armLine) {
	r.step(&a)
	r.out = append(r.out, a)
}

// address is the address of the access a: [x28, xN], [xN] or [xN, #d].
func (r *blockRun) address(a *armLine) linear {
	base, rest, two := strings.Cut(strings.Trim(a.args[len(a.args)-1], "[]"), ", ")
	n, ok := xReg(base)
	if !ok {
		return linear{}
	}
	v := r.val[n]
	if two {
		if m, ok := xReg(rest); ok {
			w := r.val[m]
			if n != baseReg || w.host {
				return linear{}
			}
			return linear{true, w.sym, w.off}
		}
		d, err := strconv.ParseInt(rest[1:], 0, 32)
		if rest[0] != '#' || err != nil {
			return linear{}
		}
		v.off += uint64(d)
	}
	return v
}

// step follows the effect of a line on the values of the registers.
func (r *blockRun) step(a *armLine) {
	if a.defs == 0 {
		return
	}
	for i := 0; i < len(r.status); i++ {
		if a.defs>>r.status[i].reg&1 != 0 {
			r.status = append(r.status[:i], r.status[i+1:]...)
			i--
		}
	}
	v, ok := r.value(a)
	for d := a.defs; d != 0; d &= d - 1 {
		if !ok {
			v = r.fresh()
		}
		r.val[bits.TrailingZeros32(d)] = v
	}
}

// value is the result of a if it is a linear form of registers and constants. a.defs is then the
// one register it writes.
func (r *blockRun) value(a *armLine) (v linear, ok bool) {
	if bits.OnesCount32(a.defs) != 1 || a.acc != accNone || len(a.args) < 2 {
		return v, false
	}
	wide := a.args[0][0] == 'x'
	src, isReg := xReg(a.args[1])
	switch a.op {
	case "mov":
		if isReg && wide {
			return r.val[src], true
		}
		c, isImm := immediate(a.args[1])
		if !wide {
			c &= 0xffffffff
		}
		return linear{off: c}, isImm
	case "movz", "movk", "movn":
		c, isImm := immediate(a.args[1])
		sh := uint64(0)
		if len(a.args) == 3 {
			var err error
			if sh, err = strconv.ParseUint(strings.TrimPrefix(a.args[2], "lsl #"), 10, 6); err != nil {
				return v, false
			}
		}
		if !isImm {
			return v, false
		}
		c <<= sh
		if a.op == "movn" {
			c = ^c
		} else if a.op == "movk" {
			old := r.val[bits.TrailingZeros32(a.defs)]
			if old.host || old.sym != 0 {
				return v, false
			}
			c |= old.off &^ (0xffff << sh)
		}
		if !wide {
			c &= 0xffffffff
		}
		return linear{off: c}, true
	case "add", "sub", "adds", "subs":
		if !wide || !isReg || len(a.args) < 3 {
			return v, false
		}
		v = r.val[src]
		if c, isImm := immediate(a.args[2]); isImm {
			if len(a.args) == 4 {
				if a.args[3] != "lsl #12" {
					return v, false
				}
				c <<= 12
			}
			if a.op[0] == 's' {
				c = -c
			}
			v.off += c
			return v, true
		}
		m, isReg := xReg(a.args[2])
		if !isReg || a.op[0] == 's' {
			return v, false
		}
		sh := uint64(0)
		if len(a.args) == 4 {
			s, found := strings.CutPrefix(a.args[3], "lsl #")
			var err error
			if sh, err = strconv.ParseUint(s, 10, 6); !found || err != nil {
				return v, false
			}
		}
		return r.sum(v, r.val[m], uint8(sh))
	case "orr": // a constant (loadImmChunks)
		c, isImm := immediate(a.args[len(a.args)-1])
		if a.args[1] != "xzr" && a.args[1] != "wzr" {
			return v, false
		}
		return linear{off: c}, isImm
	case "lsl":
		s, isImm := immediate(a.args[len(a.args)-1])
		if !wide || !isReg || !isImm || s > 3 {
			return v, false
		}
		return r.sum(linear{}, r.val[src], uint8(s))
	}
	return v, false
}

// sum is the form of a + b<<shift.
func (r *blockRun) sum(a, b linear, shift uint8) (linear, bool) {
	if b.host && (a.host || shift != 0) {
		return linear{}, false
	}
	v := linear{host: a.host || b.host, off: a.off + b.off<<shift}
	switch {
	case b.sym == 0:
		v.sym = a.sym
	case a.sym == 0 && shift == 0:
		v.sym = b.sym
	default:
		k := compositeKey{a.sym, b.sym, shift}
		if shift == 0 && k.a > k.b {
			k.a, k.b = k.b, k.a
		}
		s, ok := r.comp[k]
		if !ok {
			r.syms++
			s = r.syms
			r.comp[k], r.compOf[s] = s, k
		}
		v.sym = s
	}
	return v, true
}

// reaches reports whether an access of a's kind can use a register that is d bytes below its address.
func (a *armLine) reaches(d int64) bool {
	z := int64(a.size)
	switch a.acc {
	case accPlain:
		return d >= -256 && d <= 255 || d >= 0 && d <= 4095*z && d%z == 0
	case accOrdered: // the alignment test looks at the register
		return d >= -256 && d <= 255 && d%z == 0
	case accPair:
		return d%z == 0 && d >= -64*z && d <= 63*z
	}
	return d == 0
}

// next is the first access after i that could use a register holding v, len(r.in) if there is none.
func (r *blockRun) next(v linear, i int) int {
	for _, k := range r.uses[v.sym] {
		if k > i && v.host && r.in[k].reaches(int64(r.in[k].addr.off-v.off)) {
			return k
		}
	}
	return len(r.in)
}

// wanted reports whether an access after i that needs an address computation could use v.
func (r *blockRun) wanted(v linear, i int) bool {
	for _, k := range r.uses[v.sym] {
		if a := &r.in[k]; k > i && a.direct < 0 && a.reaches(int64(a.addr.off-v.off)) {
			return true
		}
	}
	return false
}

// free chooses a register for a shared address needed from access i on: one the instruction does
// not name, whose own value is needed last, and which no instruction names before the last use of
// the address if there is one.
func (r *blockRun) free(v linear, i int, named []uint32, keep uint32) int {
	last := i
	for _, k := range r.uses[v.sym] {
		if k > i && r.in[k].reaches(int64(r.in[k].addr.off-v.off)) {
			last = k
		}
	}
	best, score := 0, -1 // add has seen to it that some are not named
	for n := 1; n <= 6; n++ {
		if (named[r.in[i].x86]|keep)>>n&1 != 0 {
			continue
		}
		s := 0
		if r.val[n].host {
			s = r.next(r.val[n], i)
		} else {
			s = len(r.in)
		}
		for _, st := range r.status {
			if st.reg == n {
				s = min(s, len(r.in)-1)
			}
		}
		s *= 2
		clash := false
		for x := r.in[i].x86 + 1; x <= r.in[last].x86 && !clash; x++ {
			clash = named[x]>>n&1 != 0
		}
		if !clash {
			s++
		}
		if s > score {
			best, score = n, s
		}
	}
	return best
}

// place finds or computes a host address for the access a = r.in[i] and rewrites it.
func (r *blockRun) place(l *Arm64Lifter, a *armLine, i int, named []uint32) {
	a.base = -1
	want := a.addr
	find := func() int {
		best := -1
		for n := 0; n < 32; n++ {
			v := r.val[n]
			if n != baseReg && v.host && v.sym == want.sym && a.reaches(int64(want.off-v.off)) && (best < 0 || v.off == want.off) {
				best = n
			}
		}
		return best
	}
	n := find()
	if n < 0 && (a.acc == accPlain || a.acc == accExact) && !r.wanted(want, i) && (a.direct >= 0 || !r.nearby(want.sym)) {
		if a.direct >= 0 { // nothing to share, nothing to compute
			a.uses = a.dataUses() | 1<<baseReg | 1<<a.direct
			a.text = "    " + a.op + " " + a.args[0] + ", [x28, x" + strconv.Itoa(a.direct) + "]"
		}
		return
	}
	if n < 0 {
		r.compute(a, i, named)
		if n = find(); n < 0 {
			panic("lifter: no address for " + a.text)
		}
	}
	a.base, a.disp = n, int64(want.off-r.val[n].off)
	if a.acc == accOrdered {
		r.order(l, a, i, named)
		return
	}
	a.uses = a.dataUses() | 1<<n
	a.text = a.form()
}

// nearby reports whether a register holds a host address with the symbol sym.
func (r *blockRun) nearby(sym int32) bool {
	for n, v := range r.val {
		if n != baseReg && v.host && v.sym == sym {
			return true
		}
	}
	return false
}

// dataUses are the general registers whose value the access a stores.
func (a *armLine) dataUses() (m uint32) {
	if a.op[0] == 's' {
		for _, s := range a.args[:len(a.args)-1] {
			if n, ok := gpr(s); ok {
				m |= 1 << n
			}
		}
	}
	return m
}

// compute puts a host address the access a = r.in[i] reaches into a register.
func (r *blockRun) compute(a *armLine, i int, named []uint32) {
	want := a.addr
	emit := func(text string) {
		p, ok := parseArmLine(text)
		if !ok {
			panic("lifter: " + text)
		}
		p.x86 = a.x86
		r.append(p)
	}
	x := func(n int) string { return "x" + strconv.Itoa(n) }
	// From a host address too far away: one addition.
	from := -1
	for n, v := range r.val {
		if n < 31 && v.host && v.sym == want.sym {
			if d := int64(want.off - v.off); d > -4096 && d < 4096 && (from < 0 || n != baseReg) {
				from = n
			}
		}
	}
	if k, ok := r.compOf[want.sym]; ok && from < 0 {
		from = r.composite(k, want, i, named, emit)
	}
	if from < 0 {
		// The host address of the guest register, or of the lowering's address register.
		guest := -1
		for n, v := range r.val {
			if n < 31 && !v.host && v.sym == want.sym && want.sym != 0 {
				d := int64(want.off - v.off)
				if d <= -4096 || d >= 4096 {
					continue
				}
				if guest < 0 || allGuest>>guest&1 == 0 && allGuest>>n&1 != 0 || !a.reaches(int64(want.off-r.val[guest].off)) && a.reaches(d) {
					guest = n
				}
			}
		}
		if guest >= 0 {
			v := r.val[guest]
			v.host = true
			t := r.free(v, i, named, 0)
			emit("    add " + x(t) + ", x28, " + x(guest))
			from = t
		}
	}
	if from < 0 {
		// The lowering's own address register: it holds the address, or its host form.
		m := addrUses(a.args[len(a.args)-1]) &^ (1 << baseReg)
		n := bits.TrailingZeros32(m)
		v := r.val[n]
		if m == 0 || v != (linear{false, want.sym, want.off}) {
			return
		}
		v.host = true
		t := r.free(v, i, named, 0)
		emit("    add " + x(t) + ", x28, " + x(n))
		from = t
	}
	d := int64(want.off - r.val[from].off)
	if a.reaches(d) && from != baseReg {
		return
	}
	keep := uint32(0)
	if from != baseReg && r.next(r.val[from], i) < len(r.in) {
		keep = 1 << from
	}
	t := r.free(want, i, named, keep)
	if keep == 0 && from != baseReg && hostRegs>>from&1 != 0 {
		t = from
	}
	op := "add "
	if d < 0 {
		op, d = "sub ", -d
	}
	emit("    " + op + x(t) + ", " + x(from) + ", #" + itoa(d))
}

// composite computes the host form of the sum k from the host address of its first part and the
// register of the second, if both are at hand; -1 if not.
func (r *blockRun) composite(k compositeKey, want linear, i int, named []uint32, emit func(string)) int {
	try := func(a, b int32) int {
		for n, v := range r.val {
			if n >= 31 || n == baseReg || !v.host || v.sym != a {
				continue
			}
			for m, w := range r.val {
				if m >= 31 || w.host || w.sym != b {
					continue
				}
				sum := linear{true, want.sym, v.off + w.off<<k.shift}
				if d := int64(want.off - sum.off); d <= -4096 || d >= 4096 {
					continue
				}
				t := r.free(sum, i, named, 0)
				text := "    add x" + strconv.Itoa(t) + ", x" + strconv.Itoa(n) + ", x" + strconv.Itoa(m)
				if k.shift != 0 {
					text += ", lsl #" + strconv.Itoa(int(k.shift))
				}
				emit(text)
				return t
			}
		}
		return -1
	}
	t := try(k.a, k.b)
	if t < 0 && k.shift == 0 {
		t = try(k.b, k.a)
	}
	return t
}

// order gives the ordered access a = r.in[i], whose base and displacement are set, its final code.
func (r *blockRun) order(l *Arm64Lifter, a *armLine, i int, named []uint32) {
	host := r.val[a.base]
	acc := scalarAccess{indent: "    ", op: a.op, data: a.args[0], addr: "x" + strconv.Itoa(a.base)}
	known, same, s := false, false, 0
	split := splitUnknown
	if a.size == 1 || a.aligned {
		split = splitNever
	} else if a.addr.sym == 0 { // a constant address
		split = splitNever
		if (a.addr.off^(a.addr.off+uint64(a.size)-1))&16 != 0 {
			split = splitAlways
		}
	}
	if split == splitUnknown {
		for _, st := range r.status {
			if st.size == a.size && st.addr.sym == host.sym && (st.addr.off-host.off)%uint64(a.size) == 0 {
				known, same, s = true, st.last == a.addr, st.reg
			}
		}
		if known && named[a.x86]>>s&1 != 0 { // the lowering uses the register later in this instruction
			known, same = false, false
		}
		if !known {
			s = 7
			if named[a.x86]>>7&1 != 0 {
				for s = 6; s >= 0 && (named[a.x86]>>s&1 != 0 || s == a.base); s-- {
				}
			}
		}
	}
	lines := l.hostAccess(nil, acc, "x"+strconv.Itoa(s), a.disp, split, known, same)
	a.text, a.extra = lines[0], lines[1:]
	a.uses = a.dataUses() | 1<<a.base
	if split == splitUnknown {
		if known {
			a.uses |= 1 << s
		} else {
			r.kill(s)
		}
		for k := 0; k < len(r.status); k++ {
			if r.status[k].reg == s {
				r.status = append(r.status[:k], r.status[k+1:]...)
				k--
			}
		}
		if a.size > 2 {
			r.status = append(r.status, alignStatus{reg: s, addr: host, size: a.size, last: a.addr})
		}
	}
}

// kill forgets the value of a register that code outside r.in overwrites.
func (r *blockRun) kill(n int) { r.val[n] = r.fresh() }

// form is the text of the access a with its base and displacement.
func (a *armLine) form() string {
	op, addr := a.op, "[x"+strconv.Itoa(a.base)
	if a.disp != 0 {
		addr += ", #" + strconv.FormatInt(a.disp, 10)
		if z := int64(a.size); a.acc == accPlain && (a.disp < 0 || a.disp%z != 0) {
			op = op[:2] + "u" + op[2:]
		}
	}
	return "    " + op + " " + strings.Join(a.args[:len(a.args)-1], ", ") + ", " + addr + "]"
}

// finish removes what nobody needs any more, joins neighbours to pairs and hands out the lines.
func (r *blockRun) finish(b []Lowered) {
	out := r.out
	if len(out) == 0 {
		out = r.in
	}
	live := allGuest
	n := len(out)
	for i := len(out) - 1; i >= 0; i-- {
		a := &out[i]
		// A fault in between shows the guest registers, so writes to those stay.
		if a.pure && a.defs&(live|^scratchRegs) == 0 {
			continue
		}
		live = live&^a.defs | a.uses
		n--
		out[n] = *a
	}
	out = out[n:]
	for i := range b {
		b[i].Lines = append(b[i].Lines[:0], r.head[i])
	}
	for i := 0; i < len(out); i++ {
		a := &out[i]
		lines := &b[a.x86].Lines
		if i+1 < len(out) {
			if p, ok := pairUp(a, &out[i+1]); ok {
				*lines = append(*lines, p)
				i++
				continue
			}
		}
		*lines = append(append(*lines, a.text), a.extra...)
	}
}

// pairUp returns the LDP/STP that does the two plain accesses a and c. Each half of a pair of up to
// 8 bytes stays single-copy atomic, which is not promised for the 16 bytes of a Q register.
func pairUp(a, c *armLine) (string, bool) {
	if a.acc != accPlain || c.acc != accPlain || a.base < 0 || a.base != c.base || a.op != c.op ||
		a.op != "ldr" && a.op != "str" || a.args[0][0] != c.args[0][0] || strings.IndexByte("xwsd", a.args[0][0]) < 0 {
		return "", false
	}
	z := int64(a.size)
	lo := a
	if c.disp == a.disp-z {
		lo, c = c, a
	} else if c.disp != a.disp+z {
		return "", false
	}
	if lo.disp%z != 0 || lo.disp < -64*z || lo.disp > 63*z || a.op == "ldr" && lo.args[0] == c.args[0] {
		return "", false
	}
	p := armLine{op: a.op[:2] + "p", args: []string{lo.args[0], c.args[0], ""}, base: a.base, disp: lo.disp}
	return p.form(), true
}

// xReg returns the number of the register xN.
func xReg(s string) (int, bool) {
	if len(s) < 2 || s[0] != 'x' {
		return noReg, false
	}
	return gpr(s)
}

// gpr returns the number of the register xN or wN.
func gpr(s string) (int, bool) {
	if len(s) < 2 || len(s) > 3 || s[0] != 'x' && s[0] != 'w' || s[1] < '0' || s[1] > '9' {
		return noReg, false
	}
	n := int(s[1] - '0')
	if len(s) == 3 {
		if s[2] < '0' || s[2] > '9' {
			return noReg, false
		}
		n = n*10 + int(s[2]-'0')
	}
	return n, n < 31
}

func immediate(s string) (uint64, bool) {
	if len(s) < 2 || s[0] != '#' {
		return 0, false
	}
	if s[1] == '-' {
		v, err := strconv.ParseInt(s[1:], 0, 64)
		return uint64(v), err == nil
	}
	v, err := strconv.ParseUint(s[1:], 0, 64)
	return v, err == nil
}

// parseArmLine splits one line of a lowering. ok is false for a label, a branch, a call or a
// directive; op is empty for a comment. What an instruction not listed here does to the general
// registers is taken to be everything: it reads and writes all it names.
func parseArmLine(line string) (a armLine, ok bool) {
	code := asmCode(line)
	a.base = -1
	if code == "" {
		return a, true
	}
	if code[0] == '.' || strings.HasSuffix(code, ":") || isBranch(code) {
		return a, false
	}
	a.text = "    " + code
	op, rest, _ := strings.Cut(code, " ")
	a.op = op
	rest = strings.TrimSpace(rest)
	for rest != "" {
		end := strings.Index(rest, ",")
		if open := strings.IndexAny(rest, "[{"); open >= 0 && (end < 0 || open < end) && (open == 0) {
			if c := strings.IndexAny(rest, "]}"); c >= 0 {
				if e := strings.Index(rest[c:], ","); e >= 0 {
					end = c + e
				} else {
					end = -1
				}
			}
		}
		if end < 0 {
			a.args = append(a.args, rest)
			break
		}
		a.args = append(a.args, strings.TrimSpace(rest[:end]))
		rest = strings.TrimSpace(rest[end+1:])
	}
	all := uint32(0)
	for i := 0; i+1 < len(code); i++ {
		if (code[i] == 'x' || code[i] == 'w') && (i == 0 || !isAsmWordByte(code[i-1])) {
			e := i + 1
			for e < len(code) && isAsmWordByte(code[e]) {
				e++
			}
			if n, ok := gpr(code[i:e]); ok {
				all |= 1 << n
			}
			i = e - 1
		}
	}
	a.uses, a.defs = all, all
	if len(a.args) == 0 {
		return a, true
	}
	first, isGpr := gpr(a.args[0])
	zero := a.args[0] == "xzr" || a.args[0] == "wzr"
	last := a.args[len(a.args)-1]
	writeback := strings.HasSuffix(last, "!") || len(a.args) > 1 && last[0] == '#' && strings.HasSuffix(a.args[len(a.args)-2], "]")
	mem := last[0] == '[' && strings.HasSuffix(last, "]")
	switch {
	case writeback:
	case isLoadStore(op):
		if op[0] == 's' {
			a.defs = 0
		} else {
			a.defs = 0
			if isGpr {
				a.defs = 1 << first
			}
			if op == "ldp" {
				if n, ok := gpr(a.args[1]); ok {
					a.defs |= 1 << n
				}
			}
			a.uses = all&^a.defs | addrUses(last)
		}
		if mem && last != "[sp]" && !strings.HasPrefix(last, "[sp,") {
			a.acc, a.size = accPlain, loadStoreSize(op, a.args[0])
			switch {
			case op == "ldp" || op == "stp":
				a.acc = accPair
			case op[:3] == "ld1":
				a.acc = accExact
			}
		}
	case noResult(op) || !isGpr && !zero:
		a.defs = 0 // a compare, or a vector destination: every general register is a source
	case firstIsResult(op):
		a.defs = 0
		if isGpr {
			a.defs = 1 << first
		}
		a.uses = 0
		for _, s := range a.args[1:] {
			if n, ok := gpr(strings.TrimSpace(strings.TrimSuffix(strings.SplitN(s, ",", 2)[0], " "))); ok {
				a.uses |= 1 << n
			}
		}
		if op == "movk" || op == "bfi" || op == "bfxil" {
			a.uses |= a.defs
		}
		a.pure = isPure(op) && isGpr
	}
	return a, true
}

func addrUses(addr string) (m uint32) {
	for _, s := range strings.Split(strings.Trim(addr, "[]"), ", ") {
		if n, ok := gpr(s); ok {
			m |= 1 << n
		}
	}
	return m
}

func isLoadStore(op string) bool {
	switch op {
	case "ldr", "ldrb", "ldrh", "ldrsb", "ldrsh", "ldrsw", "str", "strb", "strh", "ldp", "stp", "ld1r":
		return true
	}
	return false
}

func loadStoreSize(op, data string) int {
	switch data[0] {
	case 'q':
		return 16
	case 'd':
		return 8
	case 's':
		return 4
	case 'h':
		return 2
	case 'b', '{':
		return 1
	}
	return accessSize(op, data)
}

func noResult(op string) bool {
	switch op {
	case "cmp", "cmn", "tst", "ccmp", "ccmn", "fcmp", "fcmpe", "nop", "dmb", "dsb", "isb", "msr", "rmif", "setf8", "setf16", "cfinv", "axflag":
		return true
	}
	return false
}

func isPure(op string) bool {
	switch op {
	case "mov", "movz", "movk", "movn", "orr", "add", "sub", "lsl":
		return true
	}
	return false
}

func firstIsResult(op string) bool {
	switch op {
	case "mov", "movz", "movk", "movn", "add", "adds", "sub", "subs", "and", "ands", "orr", "orn", "eor", "eon", "bic", "bics",
		"lsl", "lsr", "asr", "ror", "ubfx", "sbfx", "bfi", "bfxil", "uxtb", "uxth", "sxtb", "sxth", "sxtw", "extr",
		"cset", "csetm", "csel", "csinc", "csinv", "csneg", "mul", "madd", "msub", "smull", "umull", "smulh", "umulh", "udiv", "sdiv",
		"neg", "negs", "mvn", "clz", "rbit", "rev", "rev16", "rev32", "adc", "adcs", "sbc", "sbcs", "mrs", "adr", "adrp",
		"fmov", "umov", "smov", "fcvtzs", "fcvtzu", "fcvtns", "fcvtms", "fcvtps", "fcvtas":
		return true
	}
	return false
}
