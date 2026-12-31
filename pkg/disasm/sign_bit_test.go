package disasm

import "testing"

func TestMarkSignBits(t *testing.T) {
	for _, tc := range []struct {
		name  string
		insts []string
		want  bool
	}{
		{"mask, and 1", []string{"c5f850d1", "83e201"}, true},                          // vmovmskps edx, xmm1; and edx, 1
		{"others between", []string{"c5f850d1", "c5f850f2", "83e601", "83e201"}, true}, // vmovmskps esi, xmm2; and esi, 1
		{"and 3", []string{"c5f850d1", "83e203"}, false},                               // two signs used
		{"byte and", []string{"c5f850d1", "80e201"}, false},                            // and dl, 1 keeps bits 8 and up
		{"64-bit and", []string{"c5f850d1", "4883e201"}, false},                        // not a form compilers use here
		{"read before", []string{"c5f850d1", "89d0", "83e201"}, false},                 // mov eax, edx
		{"read as address", []string{"c5f850d1", "488d0417", "83e201"}, false},         // lea rax, [rdi+rdx]
		{"high byte read", []string{"c5f850d1", "88f0", "83e201"}, false},              // mov al, dh
		{"implicit read", []string{"c5f850d1", "99", "83e201"}, false},                 // cdq (not in the list)
		{"written before", []string{"c5f850d1", "ba01000000", "83e201"}, false},        // mov edx, 1
		{"end of block", []string{"c5f850d1"}, false},                                  // lives on
		{"other register", []string{"c5f850d1", "83e601"}, false},                      // and esi, 1
	} {
		fn, _ := buildFunction(t, []testBlock{{"a", append(tc.insts, "c3")}}, nil)
		markSignBits(fn)
		if got := fn.Blocks[fn.EntryAddr].Insts[0].SignBitOnly; got != tc.want {
			t.Errorf("%s: SignBitOnly %v, want %v", tc.name, got, tc.want)
		}
	}
}
