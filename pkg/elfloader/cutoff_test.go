// SPDX-License-Identifier: GPL-2.0-or-later

package elfloader_test

import (
	"debug/elf"
	"encoding/binary"
	"errors"
	"testing"

	"ps4-recomp/pkg/elfloader"
)

// segments in the order of the file: code, linking data, a comment, and memory without data in the file
var cutOffSegments = []struct {
	typ       elf.ProgType
	off, size uint64
}{
	{elf.PT_LOAD, 0x200, 0x100},
	{elfloader.PT_SCE_DYNLIBDATA, 0x300, 0x40},
	{0x6fffff00, 0x340, 0x20},
	{elf.PT_LOAD, 0x4000, 0},
}

func makeELF() []byte {
	d := make([]byte, 0x360)
	copy(d, "\x7fELF\x02\x01\x01\x09")
	le := binary.LittleEndian
	le.PutUint16(d[16:], uint16(elf.ET_EXEC))
	le.PutUint16(d[18:], uint16(elf.EM_X86_64))
	le.PutUint32(d[20:], 1)
	le.PutUint64(d[32:], 64) // program headers
	le.PutUint16(d[52:], 64)
	le.PutUint16(d[54:], 56)
	le.PutUint16(d[56:], uint16(len(cutOffSegments)))
	for i, s := range cutOffSegments {
		p := d[64+56*i:]
		le.PutUint32(p, uint32(s.typ))
		le.PutUint32(p[4:], uint32(elf.PF_R))
		le.PutUint64(p[8:], s.off)
		le.PutUint64(p[16:], uint64(i)*0x1000)
		le.PutUint64(p[32:], s.size)
		le.PutUint64(p[40:], 0x100)
	}
	return d
}

// makeSELF puts the ELF into a container. withEntries: each segment with data has its own entry;
// otherwise the segments are at their place after the ELF header.
func makeSELF(withEntries bool) []byte {
	image, le := makeELF(), binary.LittleEndian
	d := make([]byte, 0x20)
	copy(d, elfloader.SELFMagic[:])
	const entries = 3
	at := uint64(0x20 + entries*0x20) // of the ELF header
	for i := range uint64(entries) {
		s, e := cutOffSegments[i], make([]byte, 0x20)
		if withEntries {
			le.PutUint64(e, i<<20|1<<11)
			le.PutUint64(e[8:], at+s.off)
			le.PutUint64(e[16:], s.size)
			le.PutUint64(e[24:], s.size)
		}
		d = append(d, e...)
	}
	le.PutUint16(d[0x18:], entries)
	return append(d, image...)
}

// A file that ends before the end of its code or linking data is refused. One that only lacks data the
// loader does not need is valid.
func TestCutOff(t *testing.T) {
	load := func(d []byte) error {
		d, err := elfloader.ExtractELFFromSELF(d)
		if err == nil {
			_, err = elfloader.LoadELFBytes(d)
		}
		return err
	}
	for _, f := range []struct {
		name string
		data []byte
	}{{"ELF", makeELF()}, {"container", makeSELF(true)}, {"container without entries", makeSELF(false)}} {
		for _, c := range []struct {
			name string
			end  int // from the end of the file
			want error
		}{
			{"whole", 0, nil},
			{"without the comment", 0x20, nil},
			{"linking data cut off", 0x21, elfloader.ErrCutOff},
			{"linking data missing", 0x60, elfloader.ErrCutOff},
			{"code cut off", 0x61, elfloader.ErrCutOff},
			{"code missing", 0x160, elfloader.ErrCutOff},
		} {
			if err := load(f.data[:len(f.data)-c.end]); !errors.Is(err, c.want) {
				t.Errorf("%s, %s: %v, want %v", f.name, c.name, err, c.want)
			}
		}
	}
}
