package cli

import (
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"ps4-recomp/pkg/elfloader"
	"ps4-recomp/pkg/emitter"
)

const memcpyNID = "Q3VBxCXhUHs"

// systemModuleFile writes a PS4 library as a decrypted .sprx has it: its DT_INIT function is at
// address 0 and it exports one function, at 0x10, by NID only.
func systemModuleFile(t *testing.T) string {
	t.Helper()
	const (
		ptLoad, ptDynamic, ptDynlibData = 1, 2, 0x61000000
		codeOff, dynOff, libOff         = 0x100, 0x200, 0x300
		symOff                          = 0x20 // in the dynlib data, after the string table
	)
	le := binary.LittleEndian
	file := make([]byte, 0x400)
	copy(file, "\x7fELF\x02\x01\x01")
	le.PutUint16(file[16:], 0xfe18) // ET_SCE_DYNAMIC
	le.PutUint16(file[18:], 62)     // EM_X86_64
	le.PutUint32(file[20:], 1)
	le.PutUint64(file[32:], 64) // e_phoff
	le.PutUint16(file[52:], 64)
	le.PutUint16(file[54:], 56)
	le.PutUint16(file[56:], 3)
	for i, ph := range []struct {
		typ, flags uint32
		off, size  uint64
	}{{ptLoad, 5, codeOff, 0x20}, {ptDynamic, 4, dynOff, 0x70}, {ptDynlibData, 4, libOff, 0x50}} {
		p := file[64+56*i:]
		le.PutUint32(p, ph.typ)
		le.PutUint32(p[4:], ph.flags)
		le.PutUint64(p[8:], ph.off)
		le.PutUint64(p[32:], ph.size)
		le.PutUint64(p[40:], ph.size)
	}
	file[codeOff], file[codeOff+0x10] = 0xc3, 0xc3 // ret

	name := memcpyNID + "#A#A"
	copy(file[libOff+1:], name)
	sym := file[libOff+symOff+24:]
	le.PutUint32(sym, 1)
	sym[4] = 0x12 // global function
	le.PutUint16(sym[6:], 1)
	le.PutUint64(sym[8:], 0x10)
	for i, tag := range [][2]int64{
		{elfloader.DT_INIT, 0},
		{elfloader.DT_SCE_STRTAB, 0}, {elfloader.DT_SCE_STRSZ, symOff},
		{elfloader.DT_SCE_SYMTAB, symOff}, {elfloader.DT_SCE_SYMTABSZ, 48}, {elfloader.DT_SCE_SYMENT, 24},
	} {
		le.PutUint64(file[dynOff+16*i:], uint64(tag[0]))
		le.PutUint64(file[dynOff+16*i+8:], uint64(tag[1]))
	}
	path := filepath.Join(t.TempDir(), "libExample.sprx")
	if err := os.WriteFile(path, file, 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

// A library given with -system-module is started through its DT_INIT, even at address 0, and
// supplies its functions although host shims of the same names exist.
func TestSystemModuleReplacesHostShims(t *testing.T) {
	const slot = 0x100
	main := &elfloader.LoadedELF{
		MemoryImage:  make([]byte, 0x2000),
		MaxVAddr:     0x2000,
		SymbolByAddr: map[uint64]elfloader.Symbol{},
		SymbolByName: map[string]elfloader.Symbol{},
		Relocations:  []elfloader.Relocation{{Type: elfloader.R_X86_64_JUMP_SLOT, Offset: slot, SymName: memcpyNID + "#B#C"}},
	}
	if got := emitter.ResolveImports(main, nil)[0].Class; got != elfloader.ImportHostShim {
		t.Fatalf("without the library the import is a %v, want a host shim", got)
	}
	cfg := &Config{AppDir: t.TempDir(), SystemModules: []string{systemModuleFile(t)}}
	modules, err := loadCompanionModules(cfg, main)
	if err != nil {
		t.Fatal(err)
	}
	const base = 0x10000
	if len(modules) != 1 || modules[0].StartAddr != base {
		t.Fatalf("modules = %+v, want one at %#x", modules, base)
	}
	if want := []uint64{base}; !slices.Equal(modules[0].Init, want) || !slices.Equal(main.InitArray, want) {
		t.Errorf("start functions = %#x (module), %#x (analysis), want %#x", modules[0].Init, main.InitArray, want)
	}
	bindings := emitter.ResolveImports(main, modules)
	if got := bindings[0]; got.Class != elfloader.ImportGuestExport || got.Value != base+0x10 {
		t.Errorf("import = %+v, want the library's function at %#x", got, base+0x10)
	}

	cfg.SystemModules = []string{filepath.Join(t.TempDir(), "missing.sprx")}
	if _, err := loadCompanionModules(cfg, main); err == nil {
		t.Error("a missing system module must stop the build")
	}
}

// A library of the game that is cut off stops the build; it is not left out.
func TestCutOffModuleStopsBuild(t *testing.T) {
	file, err := os.ReadFile(systemModuleFile(t))
	if err != nil {
		t.Fatal(err)
	}
	cfg := &Config{AppDir: t.TempDir()}
	path := filepath.Join(cfg.AppDir, "libExample.prx")
	for _, size := range []int{len(file), len(file) - 0xb1} { // the linking data ends 0xb0 before the end
		if err := os.WriteFile(path, file[:size], 0o600); err != nil {
			t.Fatal(err)
		}
		main := &elfloader.LoadedELF{
			MemoryImage:  make([]byte, 0x2000),
			MaxVAddr:     0x2000,
			SymbolByAddr: map[uint64]elfloader.Symbol{},
			SymbolByName: map[string]elfloader.Symbol{},
		}
		modules, err := loadCompanionModules(cfg, main)
		if whole := size == len(file); whole && (err != nil || len(modules) != 1) || !whole && !errors.Is(err, elfloader.ErrCutOff) {
			t.Errorf("%d of %d bytes: %d modules, %v", size, len(file), len(modules), err)
		}
	}
}
