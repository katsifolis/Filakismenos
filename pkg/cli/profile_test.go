// SPDX-License-Identifier: GPL-2.0-or-later

package cli

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The profile applies to the runtime sources only, not to the code generated from the game.
func TestNinjaProfile(t *testing.T) {
	out := t.TempDir()
	files := []string{
		filepath.Join(out, "main.c"),
		filepath.Join(out, "code_000.s"),
		filepath.Join(out, "runtime", "core", "a.c"),
		filepath.Join(out, "runtime", "modules", "b.mm"),
	}
	ninja := func(profile string) string {
		t.Helper()
		if err := generateNinjaBuild(files, out, nil, filepath.Join(out, "ps4_app"), "2", profile, false, false); err != nil {
			t.Fatal(err)
		}
		b, err := os.ReadFile(filepath.Join(out, "build.ninja"))
		if err != nil {
			t.Fatal(err)
		}
		return string(b)
	}

	flags := "\n  profile = '-fprofile-use=/a b/r.profdata' -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date -Wbackend-plugin\n"
	got := ninja("/a b/r.profdata")
	for _, build := range []string{"build runtime/core/a.o: compile_c runtime/core/a.c", "build runtime/modules/b.o: compile_mm runtime/modules/b.mm"} {
		if !strings.Contains(got, build+flags) {
			t.Errorf("no profile after %q:\n%s", build, got)
		}
	}
	if n := strings.Count(got, "-fprofile-use="); n != 2 {
		t.Errorf("%d files with a profile, want 2", n)
	}
	if strings.Contains(ninja(""), "-fprofile-use=") {
		t.Error("profile flags without -profile")
	}
}

func TestParseProfile(t *testing.T) {
	dir := t.TempDir()
	elf, prof := filepath.Join(dir, "x.elf"), filepath.Join(dir, "r.profdata")
	if _, err := ParseArgs([]string{elf, "--profile", prof}); err == nil {
		t.Error("a missing profile is accepted")
	}
	if err := os.WriteFile(prof, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, err := ParseArgs([]string{"build", "--profile", prof, elf})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.Profile != prof || cfg.ElfPath != elf {
		t.Errorf("profile %q, elf %q", cfg.Profile, cfg.ElfPath)
	}
}
