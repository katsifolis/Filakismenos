package lifter

import (
	"slices"
	"strconv"
	"strings"

	"ps4-recomp/pkg/disasm"

	"golang.org/x/arch/x86/x86asm"
)

// Ordered accesses through a host address (the common form of applyTSO's accesses).
//
// The lowerings compute the guest address E of the memory operand into x16 or x17 and access
// [x28, E]. Where E is used for nothing else, applyTSO makes that register hold the host address
// instead and lets LDAPUR/STLUR (FEAT_LRCPC2, on every Apple silicon Mac) add the displacement:
//
//	add x16, x24, #8            add  x16, x28, x24
//	add x7, x16, #7             and  x7, x16, #7
//	eor x7, x7, x16        ->   cbnz x7, slow
//	tbnz x7, #4, slow           ldapur x19, [x16, #8]
//	add x7, x28, x16
//	ldapr x19, [x7]
//
// The address of the access is the same sum modulo 2^64 in either order, so it wraps, and faults,
// as before. LDAPUR/STLUR order like LDAPR/STLR.
//
// An access of z bytes (2, 4 or 8) at an address that is a multiple of z lies within one 16-byte
// granule. The check looks at the register: the memory base is page aligned and a displacement is
// folded only if it is a multiple of z, so the register is a multiple of z exactly if the guest
// address is. The slow path decides about the misaligned rest as before: LDAPUR/STLUR within a
// granule, the plain access with a fence over its end.

// foldOrdered rewrites the ordered accesses of body, the lowering of inst, to host addresses. The
// second result is false, and nothing is changed, unless all of this holds:
//   - the memory operand is neither constant (RIP-relative, absolute) nor FS-relative;
//   - body contains the text of computeEffAddr for it once, every ordered access follows it and uses
//     its register;
//   - no label or branch comes before the last access (the check's result is kept between accesses);
//   - the register appears only as the address of these accesses, until one of them loads over it or
//     an instruction before any label or branch overwrites it, if that happens;
//   - a register of x0-x7 (scratch) is not named in body.
func (l *Arm64Lifter) foldOrdered(inst disasm.Instruction, nextPC uint64, body []string, scratch string) ([]string, bool) {
	mem, ok := memOperand(inst.Inst)
	if !ok || scratch == "" || mem.Segment != 0 || mem.Base == x86asm.RIP || mem.Base == 0 && mem.Index == 0 {
		return nil, false
	}
	first := 0
	reg := ""
	for i, ln := range body {
		if a, ok := parseScalarAccess(ln); ok && a.addr != "x26" {
			first, reg = i, a.addr
			break
		}
	}
	if reg != "x16" && reg != "x17" {
		return nil, false
	}
	ea := computeEffAddr(mem, nextPC, reg)
	at := findLines(body, ea)
	from := at + len(ea) // the first line after the address computation
	if at < 0 || first < from || findLines(body[at+1:], ea) >= 0 {
		return nil, false
	}

	size := 1        // of the largest access
	live := true     // reg holds the address
	straight := true // no label or branch so far
	for i := from; i < len(body); i++ {
		code := asmCode(body[i])
		straight = straight && !strings.HasSuffix(code, ":") && !isBranch(code)
		if a, ok := parseScalarAccess(body[i]); ok && a.addr != "x26" {
			if !straight || !live || a.addr != reg || a.op[0] == 's' && a.data[1:] == reg[1:] {
				return nil, false
			}
			size = max(size, accessSize(a.op, a.data))
			live = a.data[1:] != reg[1:] // loaded over the address
		} else if live && namesReg(code, reg) {
			if !straight || !overwritesReg(code, reg) { // another path may read the address
				return nil, false
			}
			live = false
		}
	}
	out := make([]string, 0, len(body)+4)
	out = append(out, body[:at]...)
	off := int64(int32(mem.Disp))
	if off < -256 || off > 255 || off%int64(size) != 0 {
		off = 0 // added to the register
	} else if off != 0 {
		mem.Disp = 0
		ea = computeEffAddr(mem, nextPC, reg)
	}
	if src, ok := strings.CutPrefix(ea[0], "    mov "+reg+", x"); ok && len(ea) == 1 {
		out = append(out, "    add "+reg+", x28, x"+src)
	} else {
		out = append(out, ea...)
		out = append(out, "    add "+reg+", x28, "+reg)
	}
	checked := 0
	for i := from; i < len(body); i++ {
		if a, ok := parseScalarAccess(body[i]); ok && a.addr == reg {
			same := checked == accessSize(a.op, a.data)
			out = l.hostAccess(out, a, scratch, off, splitUnknown, same, same)
			checked = accessSize(a.op, a.data)
			continue
		}
		out = append(out, body[i])
	}
	return out, true
}

// hostAccess appends the ordered form of the access a at the host address in a.addr plus off.
//
// The scratch register s is 0 at the ordered access of an aligned address. For a misaligned one the
// slow path sets it to (address & 15) - (16 - z), negative if the access ends within the granule and
// positive if not; it is never 0, since 16 - z is a multiple of z. known says that s holds the
// answer for an address that is misaligned exactly if this one is, same that it is this address.
// A 2-byte access needs no register for the first question.
func (l *Arm64Lifter) hostAccess(out []string, a scalarAccess, s string, off int64, split splitKind, known, same bool) []string {
	ind, addr, disp := a.indent, "["+a.addr+"]", ""
	ordered, plain := "ldap", a.op
	if a.op[0] == 's' {
		ordered = "stl"
	}
	kind := a.op[3:] // b, h, sb, sh, sw
	if kind != "" && kind[0] == 's' || off != 0 {
		ordered += "u" // the only forms that take an offset or extend the sign
	}
	ordered += "r" + kind + " " + a.data + ", "
	if off != 0 {
		disp = "#" + strconv.FormatInt(off, 10)
		addr = "[" + a.addr + ", " + disp + "]"
		plain = a.op[:2] + "u" + a.op[2:]
	}
	size := accessSize(a.op, a.data)
	if size == 1 || split == splitNever {
		return append(out, ind+ordered+addr)
	}

	fenced := []string{ind + plain + " " + a.data + ", " + addr, ind + "dmb ishld"}
	if a.op[0] == 's' {
		fenced[0], fenced[1] = ind+"dmb ish", fenced[0]
	}
	if split == splitAlways {
		return append(out, fenced...)
	}
	var decide []string
	if !same {
		if off > 0 {
			decide = append(decide, ind+"add "+s+", "+a.addr+", "+disp)
		} else if off < 0 {
			decide = append(decide, ind+"sub "+s+", "+a.addr+", #"+strconv.FormatInt(-off, 10))
		}
		from := s
		if off == 0 {
			from = a.addr
		}
		decide = append(decide, ind+"and "+s+", "+from+", #15",
			ind+"sub "+s+", "+s+", #"+strconv.Itoa(16-size))
		if !known && (size != 2 || !l.outOfLine) {
			out = append(out, ind+"and "+s+", "+a.addr+", #"+strconv.Itoa(size-1))
		}
	}
	l.labelCounter++
	n := uitoa(l.labelCounter)
	fast, done := "L_tso_ok_"+n, "L_tso_done_"+n
	if !l.outOfLine {
		out = append(out, ind+"cbz "+s+", "+fast)
		out = append(out, decide...)
		out = append(out, ind+"tbnz "+s+", #63, "+fast)
		out = append(out, fenced...)
		return append(out, ind+"b "+done, fast+":", ind+ordered+addr, done+":")
	}
	slow, over := "L_tso_slow_"+n, "L_tso_split_"+n
	l.slowPaths = append(l.slowPaths, slow+":")
	l.slowPaths = append(l.slowPaths, decide...)
	l.slowPaths = append(l.slowPaths, ind+"tbz "+s+", #63, "+over, ind+"b "+fast, over+":")
	l.slowPaths = append(l.slowPaths, fenced...)
	l.slowPaths = append(l.slowPaths, ind+"b "+done)
	test := ind + "cbnz " + s + ", "
	if size == 2 {
		test = ind + "tbnz " + a.addr + ", #0, "
	}
	return append(out, test+slow, fast+":", ind+ordered+addr, done+":")
}

// memOperand returns the memory operand of inst if it has exactly one.
func memOperand(inst x86asm.Inst) (mem x86asm.Mem, ok bool) {
	for _, a := range inst.Args {
		if m, isMem := a.(x86asm.Mem); isMem {
			if ok {
				return mem, false
			}
			mem, ok = m, true
		}
	}
	return mem, ok
}

// findLines returns the index of the first occurrence of want in lines, -1 if there is none.
func findLines(lines, want []string) int {
	for i := 0; i+len(want) <= len(lines); i++ {
		if slices.Equal(lines[i:i+len(want)], want) {
			return i
		}
	}
	return -1
}

// asmCode returns a line of the lowering without its comment and surrounding blanks.
func asmCode(line string) string {
	if i := strings.Index(line, "//"); i >= 0 {
		line = line[:i]
	}
	return strings.TrimSpace(line)
}

// namesReg reports whether code names the register xN or wN, given as xN.
func namesReg(code, reg string) bool {
	for i := 1; i+len(reg)-1 <= len(code); i++ {
		if code[i:i+len(reg)-1] != reg[1:] || code[i-1] != 'x' && code[i-1] != 'w' ||
			i > 1 && isAsmWordByte(code[i-2]) || i+len(reg)-1 < len(code) && isAsmWordByte(code[i+len(reg)-1]) {
			continue
		}
		return true
	}
	return false
}

// overwritesReg reports whether code is an instruction that writes the whole register given as xN
// (a write of wN clears the upper half) without reading it. Only the mnemonics listed are known.
func overwritesReg(code, reg string) bool {
	op, rest, ok := cutAsmToken(code)
	if !ok {
		return false
	}
	switch op {
	case "mov", "movz", "add", "adds", "sub", "subs", "and", "ands", "orr", "eor", "lsl", "lsr", "asr",
		"ubfx", "sbfx", "uxtb", "uxth", "sxtb", "sxth", "sxtw", "cset", "mrs", "mul", "neg", "mvn":
	default:
		return false
	}
	dst, src, ok := strings.Cut(strings.TrimSpace(rest), ",")
	return ok && len(dst) == len(reg) && (dst[0] == 'x' || dst[0] == 'w') && dst[1:] == reg[1:] && !namesReg(src, reg)
}

// isBranch reports whether code may continue anywhere but at the next line.
func isBranch(code string) bool {
	op, _, _ := strings.Cut(code, " ")
	switch op {
	case "b", "bl", "blr", "br", "ret", "cbz", "cbnz", "tbz", "tbnz", "brk", "svc":
		return true
	}
	return strings.HasPrefix(op, "b.")
}

// retargetLea makes the last line of ea, an address computed into x16, write the LEA destination
// desc (32 or 64 bits) instead of x16. Only that line changes, so the destination goes from its old
// value to the result in one step (the runtime reads the registers of suspended threads), and base
// and index may be the destination. In the 32-bit form ADD, SUB, LSL and MOV give the low half of
// the sum and clear the upper one. False, and ea unchanged, for a constant: MOVK reads x16.
func retargetLea(ea []string, desc Arm64RegDesc) bool {
	last := len(ea) - 1
	op, operands, ok := strings.Cut(ea[last], " x16, ")
	switch strings.TrimSpace(op) {
	case "add", "sub", "lsl":
	case "mov":
		ok = ok && operands[0] == 'x'
	default:
		return false
	}
	if !ok {
		return false
	}
	dst := desc.X
	if desc.Size == 4 {
		dst, operands = desc.W, strings.ReplaceAll(operands, "x", "w")
	}
	ea[last] = op + " " + dst + ", " + operands
	return true
}
