package lifter

// shuffleLanes is a 128-bit shuffle of two vectors: the source lane of each 32-bit result
// lane, 0-3 from the first vector and 4-7 from the second.
type shuffleLanes [4]uint8

// oneInstShuffles are the shuffles of vectors a and b that take one instruction ("%d", "%a"
// and "%b" stand for the registers). All of them copy bits, so NaNs keep their payload.
var oneInstShuffles = []struct {
	lanes shuffleLanes
	inst  string
}{
	{shuffleLanes{0, 1, 2, 3}, "    mov %d.16b, %a.16b"},
	{shuffleLanes{0, 0, 0, 0}, "    dup %d.4s, %a.s[0]"},
	{shuffleLanes{1, 1, 1, 1}, "    dup %d.4s, %a.s[1]"},
	{shuffleLanes{2, 2, 2, 2}, "    dup %d.4s, %a.s[2]"},
	{shuffleLanes{3, 3, 3, 3}, "    dup %d.4s, %a.s[3]"},
	{shuffleLanes{1, 0, 3, 2}, "    rev64 %d.4s, %a.4s"},
	{shuffleLanes{0, 1, 4, 5}, "    zip1 %d.2d, %a.2d, %b.2d"},
	{shuffleLanes{2, 3, 6, 7}, "    zip2 %d.2d, %a.2d, %b.2d"},
	{shuffleLanes{0, 4, 1, 5}, "    zip1 %d.4s, %a.4s, %b.4s"},
	{shuffleLanes{2, 6, 3, 7}, "    zip2 %d.4s, %a.4s, %b.4s"},
	{shuffleLanes{0, 2, 4, 6}, "    uzp1 %d.4s, %a.4s, %b.4s"},
	{shuffleLanes{1, 3, 5, 7}, "    uzp2 %d.4s, %a.4s, %b.4s"},
	{shuffleLanes{0, 4, 2, 6}, "    trn1 %d.4s, %a.4s, %b.4s"},
	{shuffleLanes{1, 5, 3, 7}, "    trn2 %d.4s, %a.4s, %b.4s"},
	{shuffleLanes{1, 2, 3, 4}, "    ext %d.16b, %a.16b, %b.16b, #4"},
	{shuffleLanes{2, 3, 4, 5}, "    ext %d.16b, %a.16b, %b.16b, #8"},
	{shuffleLanes{3, 4, 5, 6}, "    ext %d.16b, %a.16b, %b.16b, #12"},
	{shuffleLanes{4, 5, 6, 7}, "    mov %d.16b, %b.16b"},
}

// expandShuffle fills the register names into a template of oneInstShuffles.
func expandShuffle(inst, d, a, b string) string {
	out := make([]byte, 0, len(inst)+6)
	for i := 0; i < len(inst); i++ {
		if inst[i] != '%' {
			out = append(out, inst[i])
			continue
		}
		i++
		switch inst[i] {
		case 'd':
			out = append(out, d...)
		case 'a':
			out = append(out, a...)
		default:
			out = append(out, b...)
		}
	}
	return string(out)
}

// appendShuffle appends d = lanes of (a, b). It starts from the one-instruction shuffle that
// already puts the most lanes in place and inserts the others. d may be a or b; v28 is scratch.
func appendShuffle(lines []string, d, a, b string, lanes shuffleLanes) []string {
	same := func(x, y uint8) bool { return x == y || a == b && x&3 == y&3 }
	best, bestCost := 0, 99
	for i := range oneInstShuffles {
		cost := 0
		for h := 0; h < 4; h += 2 {
			got, want := oneInstShuffles[i].lanes[h:h+2], lanes[h:h+2]
			lo, hi := same(got[0], want[0]), same(got[1], want[1])
			switch {
			case lo && hi:
			case !lo && !hi && !(want[0]&1 == 0 && want[1] == want[0]+1):
				cost += 2
			default:
				cost++
			}
		}
		if cost < bestCost {
			best, bestCost = i, cost
		}
	}
	if a == b && same(lanes[0], 3) && same(lanes[1], 2) && same(lanes[2], 1) && same(lanes[3], 0) {
		return append(lines, "    rev64 "+d+".4s, "+a+".4s", "    ext "+d+".16b, "+d+".16b, "+d+".16b, #8")
	}
	first := oneInstShuffles[best]
	if bestCost == 0 {
		if best == 0 && d == a {
			return lines
		}
		return append(lines, expandShuffle(first.inst, d, a, b))
	}
	if a == b && same(lanes[0], 3) && same(lanes[1], 2) && same(lanes[2], 1) && same(lanes[3], 0) {
		return append(lines, "    rev64 "+d+".4s, "+a+".4s", "    ext "+d+".16b, "+d+".16b, "+d+".16b, #8")
	}

	// The inserts read a and b after the first instruction wrote its result: build it in v28
	// if d is one of them, except when d already holds a and only lanes of b are inserted.
	t := d
	inPlace := best == 0 && d == a && a != b
	for i, l := range lanes {
		if l < 4 && l != uint8(i) {
			inPlace = false
		}
	}
	if !inPlace {
		if d == a || d == b {
			t = "v28"
		}
		lines = append(lines, expandShuffle(first.inst, t, a, b))
	}
	from := func(l uint8) string {
		if l < 4 {
			return a
		}
		return b
	}
	for h := 0; h < 4; h += 2 {
		lo, hi := same(first.lanes[h], lanes[h]), same(first.lanes[h+1], lanes[h+1])
		if !lo && !hi && lanes[h]&1 == 0 && lanes[h+1] == lanes[h]+1 {
			lines = append(lines, "    mov "+t+".d["+itoa(int64(h/2))+"], "+from(lanes[h])+".d["+itoa(int64(lanes[h]&3/2))+"]")
			continue
		}
		for i := h; i < h+2; i++ {
			if !same(first.lanes[i], lanes[i]) {
				lines = append(lines, "    mov "+t+".s["+itoa(int64(i))+"], "+from(lanes[i])+".s["+itoa(int64(lanes[i]&3))+"]")
			}
		}
	}
	if t != d {
		lines = append(lines, "    mov "+d+".16b, "+t+".16b")
	}
	return lines
}

// shuffleImm4 decodes the immediate of SHUFPS (PSHUFD and VPERMILPS when both sources are the
// same vector): two lanes of the first source, then two of the second.
func shuffleImm4(imm uint8) shuffleLanes {
	return shuffleLanes{imm & 3, imm >> 2 & 3, 4 + imm>>4&3, 4 + imm>>6&3}
}

// shuffleImm2 decodes two selector bits of SHUFPD or VPERMILPD for one 128-bit lane.
func shuffleImm2(imm uint8) shuffleLanes {
	lo, hi := imm&1*2, imm>>1&1*2
	return shuffleLanes{lo, lo + 1, 4 + hi, 5 + hi}
}
