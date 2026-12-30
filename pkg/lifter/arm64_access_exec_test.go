package lifter

import (
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"testing"

	"golang.org/x/arch/x86/x86asm"
)

// accessOp is an instruction with a memory operand; the operand's encoding is filled in by accessAddr.
type accessOp struct {
	name string
	size int
	op   string // prefixes and opcode, hex
	reg  int    // ModRM.reg
	imm  string // immediate, hex
	cmp  uint64 // flags to compare; 0: all, fDF: none
}

// accessAddr is one address form: the operand's bytes and the registers that make it name addr.
type accessAddr struct {
	name string
	enc  func(reg int) string
	regs func(addr uint64) map[x86asm.Reg]uint64
}

func modrm(mod, reg, rm int) string { return fmt.Sprintf("%02x", mod<<6|reg<<3|rm) }

func disp32(d int32) string {
	var b [4]byte
	binary.LittleEndian.PutUint32(b[:], uint32(d))
	return hex.EncodeToString(b[:])
}

// accessForms: [rdi+d], [rdi+rcx*s+d] and [rcx*s+d32], with displacements inside and outside the
// range of an unscaled ARM offset, multiples of the access size and others.
func accessForms() []accessAddr {
	var forms []accessAddr
	const rcx, rdi = 1, 7
	for _, d := range []int32{0, -4, 1, 4, 8, 2, -2, 12, 20, 127, -1, -8, -128, 248, 255, 256, 264, -256, -257, 4095, 4096, 0x12348, -0x12348} {
		short := d >= -128 && d <= 127
		enc := func(reg, rm int, sib string) string {
			switch {
			case d == 0:
				return modrm(0, reg, rm) + sib
			case short:
				return modrm(1, reg, rm) + sib + fmt.Sprintf("%02x", uint8(d))
			}
			return modrm(2, reg, rm) + sib + disp32(d)
		}
		forms = append(forms, accessAddr{fmt.Sprintf("[rdi%+d]", d),
			func(reg int) string { return enc(reg, rdi, "") },
			func(addr uint64) map[x86asm.Reg]uint64 {
				return map[x86asm.Reg]uint64{x86asm.RDI: addr - uint64(int64(d))}
			}})
		if d != 0 && d != 8 && d != -1 && d != 256 && d != 0x12348 {
			continue
		}
		for sh, idx := range []uint64{0x2000000000000003, 0xfffffffffffffffd, 0x4000000000000002, 5} {
			// indices whose scaled value wraps, is negative, or is small
			sib := fmt.Sprintf("%02x", sh<<6|rcx<<3|rdi)
			forms = append(forms, accessAddr{fmt.Sprintf("[rdi+rcx*%d%+d]", 1<<sh, d),
				func(reg int) string { return enc(reg, 4, sib) },
				func(addr uint64) map[x86asm.Reg]uint64 {
					return map[x86asm.Reg]uint64{x86asm.RCX: idx, x86asm.RDI: addr - uint64(int64(d)) - idx<<sh}
				}})
		}
	}
	forms = append(forms, accessAddr{"[rcx-16]", // no base register: SIB with an index only
		func(reg int) string { return modrm(0, reg, 4) + fmt.Sprintf("%02x", rcx<<3|5) + disp32(-16) },
		func(addr uint64) map[x86asm.Reg]uint64 { return map[x86asm.Reg]uint64{x86asm.RCX: addr + 16} }})
	return forms
}

var accessOps = []accessOp{
	{name: "mov al, m", size: 1, op: "8a"},
	{name: "mov m, dl", size: 1, op: "88", reg: 2},
	{name: "movzx eax, byte m", size: 1, op: "0fb6"},
	{name: "movsx rax, byte m", size: 1, op: "480fbe"},
	{name: "add byte m, dl", size: 1, op: "00", reg: 2},
	{name: "setc m", size: 1, op: "0f92"},
	{name: "mov ax, m", size: 2, op: "668b"},
	{name: "mov m, dx", size: 2, op: "6689", reg: 2},
	{name: "movzx eax, word m", size: 2, op: "0fb7"},
	{name: "movsx eax, word m", size: 2, op: "0fbf"},
	{name: "movsx rax, word m", size: 2, op: "480fbf"},
	{name: "xor word m, dx", size: 2, op: "6631", reg: 2, cmp: fCF | fZF | fSF | fOF},
	{name: "mov byte m, 0", size: 1, op: "c6", imm: "00"},
	{name: "mov dword m, 0", size: 4, op: "c7", imm: "00000000"},
	{name: "mov word m, 0", size: 2, op: "66c7", imm: "0000"},
	{name: "mov eax, m", size: 4, op: "8b"},
	{name: "mov m, edx", size: 4, op: "89", reg: 2},
	{name: "movsxd rax, m", size: 4, op: "4863"},
	{name: "mov dword m, imm", size: 4, op: "c7", imm: "785634f2"},
	{name: "add m, edx", size: 4, op: "01", reg: 2},
	{name: "adc edx, m", size: 4, op: "13", reg: 2},
	{name: "sbb m, edx", size: 4, op: "19", reg: 2},
	{name: "inc dword m", size: 4, op: "ff"},
	{name: "neg dword m", size: 4, op: "f7", reg: 3},
	{name: "not dword m", size: 4, op: "f7", reg: 2},
	{name: "shl dword m, 3", size: 4, op: "c1", reg: 4, imm: "03", cmp: fCF | fZF | fSF},
	{name: "cmp dword m, 7", size: 4, op: "83", reg: 7, imm: "07"},
	{name: "test m, edx", size: 4, op: "85", reg: 2},
	{name: "cmovc edx, m", size: 4, op: "0f42", reg: 2},
	{name: "mov rax, m", size: 8, op: "488b"},
	{name: "mov m, rdx", size: 8, op: "4889", reg: 2},
	{name: "mov qword m, -2", size: 8, op: "48c7", imm: "feffffff"},
	{name: "mov qword m, 0", size: 8, op: "48c7", imm: "00000000"},
	{name: "or m, rdx", size: 8, op: "4809", reg: 2, cmp: fCF | fZF | fSF | fOF},
	{name: "sub rdx, m", size: 8, op: "482b", reg: 2},
	{name: "dec qword m", size: 8, op: "48ff", reg: 1},
	{name: "imul rdx, m", size: 8, op: "480faf", reg: 2, cmp: fCF | fOF},
	{name: "push m", size: 8, op: "ff", reg: 6},
	{name: "pop m", size: 8, op: "8f"},
	{name: "mov rdi, m", size: 8, op: "488b", reg: 7}, // overwrites the base register
}

// Every scalar access form at every position in a 16-byte granule, over the boundary included, with
// addresses that wrap around 2^64. An LDAPR/STLR or LDAPUR/STLUR over the boundary would fault.
func TestExecAccessForms(t *testing.T) {
	pattern := make([]byte, 96)
	for i := range pattern {
		pattern[i] = byte(i*37 + 0x81)
	}
	stack := make([]byte, 16)
	for i := range stack {
		stack[i] = byte(0xc3 - i*11)
	}
	const at = 0x820
	var cases []execCase
	forms := accessForms()
	for oi, op := range accessOps {
		for fi, f := range forms {
			for off := 0; off < 16; off++ {
				// Every operation at every offset with the first forms, a third of the combinations with
				// the others.
				if (oi+fi+off)%3 != 0 && fi > 7 {
					continue
				}
				regs := f.regs(execMemBase + at + uint64(off))
				regs[x86asm.RAX] = 0x1122334455667788
				regs[x86asm.RDX] = 0x99aabbccddeeff01
				regs[x86asm.RSP] = execRSP
				flags := uint64(0)
				if off&1 != 0 {
					flags = fCF | fOF
				}
				cases = append(cases, execCase{
					name:     fmt.Sprintf("%s, m=%s offset %d", op.name, f.name, off),
					code:     []string{op.op + f.enc(op.reg) + op.imm},
					regs:     regs,
					flags:    flags,
					mem:      map[int][]byte{at - 32: pattern, execRSP - execMemBase: stack},
					cmpFlags: op.cmp,
				})
			}
		}
	}
	runExecCases(t, cases)
}

// Two accesses that share a granule or an address register, and an address register the next
// instruction reads: nothing of an address computation may leak into guest registers.
func TestExecAccessSequences(t *testing.T) {
	var cases []execCase
	for off := uint64(0); off < 16; off++ {
		regs := map[x86asm.Reg]uint64{x86asm.RDI: execMemBase + 0x400 + off, x86asm.RCX: 2, x86asm.RAX: 0x0123456789abcdef,
			x86asm.RSI: execMemBase + 0x600 + 15 - off, x86asm.RDX: 0xfedcba9876543210}
		cases = append(cases, execCase{
			name: fmt.Sprintf("sequence at %d", off),
			code: []string{
				"48894708", // mov [rdi+8], rax
				"8b4f0c",   // mov ecx, [rdi+12]
				"014f04",   // add [rdi+4], ecx
				"66895602", // mov [rsi+2], dx
				"488b1e",   // mov rbx, [rsi]
				"48031f",   // add rbx, [rdi]
				"48871f",   // xchg [rdi], rbx
				"488d7f08", // lea rdi, [rdi+8]
				"488b17",   // mov rdx, [rdi]
			},
			regs: regs,
		})
	}
	runExecCases(t, cases)
}

// AND, OR, XOR and TEST with immediates that are ARM logical immediates and others, on registers and
// memory, with all flags they define.
func TestExecLogicImmediates(t *testing.T) {
	imms := []uint32{0, 1, 2, 5, 7, 0x80, 0xff, 0x101, 0xff00, 0xffff, 0x10001, 0x55555555, 0x33333333, 0x0f0f0f0f,
		0x3fffffff, 0x7fffffff, 0x80000000, 0x80000001, 0xc0000003, 0xedb88320, 0xfffffff0, 0xfffffffe, 0xffff0000, 0xffffffff}
	regs := map[x86asm.Reg]uint64{x86asm.RDX: 0x8123456789abcdef, x86asm.RSI: execMemBase + 0x40}
	mem := map[int][]byte{0x40: {0x21, 0x43, 0x65, 0x87, 0x78, 0x56, 0x34, 0x92}}
	var cases []execCase
	for _, imm := range imms {
		for _, op := range []struct {
			name, code string
			reg        int
		}{{"and", "81", 4}, {"or", "81", 1}, {"xor", "81", 6}, {"test", "f7", 0}} {
			for _, rex := range []string{"", "48"} {
				for _, m := range []struct {
					name string
					mod  int
					rm   int
				}{{"rdx", 3, 2}, {"[rsi]", 0, 6}} {
					for _, tail := range []struct {
						name string
						code []string
					}{{"", nil}, {", flags dead", []string{"39d1"}}} { // cmp ecx, edx
						cases = append(cases, execCase{
							name:     fmt.Sprintf("%s%s %s, %#x%s", rex, op.name, m.name, imm, tail.name),
							code:     append([]string{rex + op.code + modrm(m.mod, op.reg, m.rm) + disp32(int32(imm))}, tail.code...),
							regs:     regs,
							flags:    fCF | fOF,
							mem:      mem,
							cmpFlags: fCF | fZF | fSF | fOF,
						})
					}
				}
			}
		}
	}
	runExecCases(t, cases)
}

// LEA with the destination among its operands, for both operand sizes and all displacement forms.
func TestExecLeaDestinations(t *testing.T) {
	var cases []execCase
	regs := map[x86asm.Reg]uint64{x86asm.RCX: 0xfffffff0_80000003, x86asm.RDI: 0x7fffffff_fffffff1, x86asm.RAX: 0x1122334455667788}
	for _, f := range accessForms() {
		for _, rex := range []string{"", "48", "66"} {
			for _, dst := range []int{0, 1, 4, 7} { // rax, rcx, rsp, rdi
				if dst == 4 && rex != "48" {
					continue
				}
				cases = append(cases, execCase{name: fmt.Sprintf("%s lea r%d, %s", rex, dst, f.name),
					code: []string{rex + "8d" + f.enc(dst)}, regs: regs})
			}
		}
	}
	cases = append(cases,
		execCase{name: "lea rax, [rsp+8]", code: []string{"488d442408"}},
		execCase{name: "lea rsp, [rsp-0x2000]", code: []string{"488da42400e0ffff"}},
		execCase{name: "lea rax, [0x1234]", code: []string{"488d042534120000"}},
		execCase{name: "lea eax, [-1]", code: []string{"8d0425ffffffff"}},
		execCase{name: "lea rax, [0]", code: []string{"488d042500000000"}})
	runExecCases(t, cases)
}
