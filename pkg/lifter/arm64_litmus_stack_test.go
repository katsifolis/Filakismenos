// SPDX-License-Identifier: GPL-2.0-or-later

package lifter

import "testing"

// Memory order of accesses through RSP and RBP that another thread takes part in: a counter in the
// frame of the thread that waits for it, and RBP as an ordinary pointer. RSI, RDI, the results and the
// registers are those of litmusTests.

const (
	stkShare = "4c8d4c24f8 4c894f20"     // lea r9, [rsp-8]; mov [rdi+0x20], r9: Y is a slot of the frame, and shared
	stkLdY   = "8b4424f8"                // mov eax, [rsp-8]
	stkLdX   = "8b8c2478ffffff"          // mov ecx, [rsp-0x88]: X as a slot of the frame, 128 bytes below Y
	stkRbpY  = "4889fd"                  // mov rbp, rdi
	stkRbpX  = "4889f5"                  // mov rbp, rsi
	stkLdB   = "8b4508"                  // mov eax, [rbp+8]
	stkStB   = "c7450801000000"          // mov dword [rbp+8], 1
	stkStB2  = "c7858800000001000000"    // mov dword [rbp+0x88], 1: Y when RBP is &X[i]
	stkWait  = "8b45f8 85c0 75f9"        // l: mov eax, [rbp-8]; test eax, eax; jne l
	stkGet   = "488b4708 4885c0 74f7"    // l: mov rax, [rdi+8]; test rax, rax; je l
	stkHand  = "488d45f8 48894708"       // lea rax, [rbp-8]; mov [rdi+8], rax
	stkEnter = "4889e5 c745f801000000"   // mov rbp, rsp; mov dword [rbp-8], 1: the counter
	stkZero  = "c745f000000000"          // mov dword [rbp-16], 0: the result
	stkRes   = "c740f801000000"          // mov dword [rax-8], 1: the result, from the worker
	stkLock  = "f0ff08"                  // lock dec dword [rax]
	stkDec   = "8300ff"                  // add dword [rax], -1
	stkClear = "c70000000000"            // mov dword [rax], 0
	stkVSt   = "c5f82906"                // vmovaps [rsi], xmm0: the result as a vector
	stkVLd   = "c5f8284e00 c4e37916c902" // vmovaps xmm1, [rsi]; vpextrd ecx, xmm1, 2
)

func stackLitmusTests() []litmusTest {
	mp := "a1 == 1 && c1 == 0"
	late := "c1 != 1" // the thread that waited does not see the result
	wr := litStX + " " + litStY
	rd := litLdYa + " " + litLdXc
	wait := func(res, load string) string { return stkEnter + res + " " + stkHand + " " + stkWait + " " + load }
	r := []litmusTest{
		{"flag in the frame", []string{wr, "@" + stkShare + " " + stkLdY + " " + litLdXc}, mp, false},
		{"flag and result in the frame", []string{wr, "@" + stkShare + " " + stkLdY + " " + stkLdX}, mp, false},
		{"RBP as a pointer, load", []string{wr, stkRbpY + " " + stkLdB + " " + litLdXc}, mp, false},
		{"RBP as a pointer, both stores", []string{stkRbpX + " " + stkStB + " " + stkStB2, rd}, mp, false},
		{"wait, lock dec", []string{stkGet + " " + litStX + " " + stkLock, wait("", litLdXc)}, late, false},
		{"wait, dec", []string{stkGet + " " + litStX + " " + stkDec, wait("", litLdXc)}, late, false},
		{"wait, store", []string{stkGet + " " + litStX + " " + stkClear, wait("", litLdXc)}, late, false},
		{"wait, result in the frame", []string{stkGet + " " + stkRes + " " + stkLock, wait(" "+stkZero, "8b4df0")}, late, false},
		{"wait, vector result", []string{stkGet + " " + stkVSt + " " + stkLock, wait("", stkVLd)}, late, false},
	}
	for _, lt := range r[:len(r):len(r)] { // as if the frame and RBP were always private
		r = append(r, litmusTest{lt.name + ", taken as private", []string{"!" + lt.threads[0], "!" + lt.threads[1]}, lt.forbidden, true})
	}
	return r
}

func TestLitmusStack(t *testing.T) { runLitmus(t, stackLitmusTests()) }
