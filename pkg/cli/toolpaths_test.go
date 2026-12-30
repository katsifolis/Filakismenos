// SPDX-License-Identifier: GPL-2.0-or-later

package cli

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"ps4-recomp/pkg/emitter"
)

func touch(t *testing.T, path string, mode os.FileMode) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("x"), mode); err != nil {
		t.Fatal(err)
	}
}

func fakeLook(path string, err error) func(string) (string, error) {
	return func(string) (string, error) { return path, err }
}

func TestNinjaBundledWinsOverPath(t *testing.T) {
	kit := t.TempDir()
	touch(t, filepath.Join(kit, "bin", "ninja"), 0o755)
	if got := ninjaIn([]string{kit}, fakeLook("/usr/bin/ninja", nil)); got != filepath.Join(kit, "bin", "ninja") {
		t.Fatalf("got %q", got)
	}
}

func TestNinjaSiblingBinDir(t *testing.T) {
	kit := t.TempDir()
	touch(t, filepath.Join(kit, "bin", "ninja"), 0o755)
	exeDir := filepath.Join(kit, "libexec")
	if err := os.MkdirAll(exeDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if got := ninjaIn([]string{exeDir}, fakeLook("", errors.New("no"))); got != filepath.Join(exeDir, "..", "bin", "ninja") {
		t.Fatalf("got %q", got)
	}
}

func TestNinjaFallsBackToPath(t *testing.T) {
	if got := ninjaIn([]string{t.TempDir()}, fakeLook("/usr/bin/ninja", nil)); got != "/usr/bin/ninja" {
		t.Fatalf("got %q", got)
	}
	if got := ninjaIn([]string{t.TempDir()}, fakeLook("", errors.New("no"))); got != "" {
		t.Fatalf("got %q, want empty", got)
	}
}

func TestNinjaIgnoresNonExecutable(t *testing.T) {
	kit := t.TempDir()
	touch(t, filepath.Join(kit, "bin", "ninja"), 0o644)
	if got := ninjaIn([]string{kit}, fakeLook("/usr/bin/ninja", nil)); got != "/usr/bin/ninja" {
		t.Fatalf("got %q", got)
	}
}

func noPkgConfig(...string) ([]byte, error) { return nil, errors.New("no pkg-config") }

func TestFreeTypeBundled(t *testing.T) {
	kit := t.TempDir()
	ft := filepath.Join(kit, "3rdparty", "freetype")
	touch(t, filepath.Join(ft, "include", "freetype2", "ft2build.h"), 0o644)
	touch(t, filepath.Join(ft, "lib", "libfreetype.a"), 0o644)
	touch(t, filepath.Join(ft, "lib", "libpng16.a"), 0o644)
	cflags, libs := freeTypeIn([]string{kit}, noPkgConfig, "/nonexistent")
	if want := []string{"-I" + ft + "/include/freetype2"}; !slices.Equal(cflags, want) {
		t.Fatalf("cflags %v, want %v", cflags, want)
	}
	want := []string{ft + "/lib/libfreetype.a", ft + "/lib/libpng16.a", "-lz", "-lbz2"}
	if !slices.Equal(libs, want) {
		t.Fatalf("libs %v, want %v", libs, want)
	}
}

func TestFreeTypeBundledWithoutPNG(t *testing.T) {
	kit := t.TempDir()
	ft := filepath.Join(kit, "3rdparty", "freetype")
	touch(t, filepath.Join(ft, "include", "freetype2", "ft2build.h"), 0o644)
	touch(t, filepath.Join(ft, "lib", "libfreetype.a"), 0o644)
	_, libs := freeTypeIn([]string{kit}, noPkgConfig, "/nonexistent")
	if want := []string{ft + "/lib/libfreetype.a", "-lz", "-lbz2"}; !slices.Equal(libs, want) {
		t.Fatalf("libs %v, want %v", libs, want)
	}
}

func TestFreeTypePkgConfig(t *testing.T) {
	pc := func(args ...string) ([]byte, error) {
		if slices.Contains(args, "--cflags") {
			return []byte("-I/x/include/freetype2 -I/x/include\n"), nil
		}
		return []byte("-L/x/lib -lfreetype\n"), nil
	}
	cflags, libs := freeTypeIn([]string{t.TempDir()}, pc, "/nonexistent")
	if !slices.Equal(cflags, []string{"-I/x/include/freetype2", "-I/x/include"}) || !slices.Equal(libs, []string{"-L/x/lib", "-lfreetype"}) {
		t.Fatalf("got %v %v", cflags, libs)
	}
}

func TestFreeTypeHomebrewAndNone(t *testing.T) {
	brew := t.TempDir()
	if err := os.MkdirAll(filepath.Join(brew, "include", "freetype2"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(brew, "lib"), 0o755); err != nil {
		t.Fatal(err)
	}
	cflags, libs := freeTypeIn(nil, noPkgConfig, brew)
	if !slices.Equal(cflags, []string{"-I" + brew + "/include/freetype2"}) || !slices.Equal(libs, []string{"-L" + brew + "/lib", "-lfreetype"}) {
		t.Fatalf("got %v %v", cflags, libs)
	}
	cflags, libs = freeTypeIn(nil, noPkgConfig, "/nonexistent")
	if cflags != nil || libs != nil {
		t.Fatalf("got %v %v, want nil", cflags, libs)
	}
}

func TestShellQuote(t *testing.T) {
	for in, want := range map[string]string{
		"-O3":                   "-O3",
		"-I/w/3rdparty/ft":      "-I/w/3rdparty/ft",
		"-I/A/PS4 Recomp.app/x": "'-I/A/PS4 Recomp.app/x'",
		"it's":                  `'it'\''s'`,
		"":                      "''",
		"$HOME":                 "'$HOME'",
	} {
		if got := shellQuote(in); got != want {
			t.Errorf("shellQuote(%q) = %q, want %q", in, got, want)
		}
	}
}

// Paths may contain a space ("PS4 Recomp.app"): build.ninja must hand each of them to the
// shell as one argument, and escape them in build lines.
func TestNinjaBuildPathsWithSpace(t *testing.T) {
	root := filepath.Join(t.TempDir(), "PS4 Recomp.app")
	outDir := filepath.Join(root, "out dir")
	inc := filepath.Join(root, "engine", "3rdparty", "it's lib")
	src := filepath.Join(outDir, "src a", "x.c")
	touch(t, src, 0o644)
	if err := generateNinjaBuild([]string{src}, outDir, []string{inc}, filepath.Join(outDir, "ps4 app"), "2", "", false, false); err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile(filepath.Join(outDir, "build.ninja"))
	if err != nil {
		t.Fatal(err)
	}
	text := string(data)
	var cflags string
	for _, line := range strings.Split(text, "\n") {
		if v, ok := strings.CutPrefix(line, "cflags = "); ok {
			cflags = v
		}
	}
	if cflags == "" {
		t.Fatalf("no cflags in build.ninja:\n%s", text)
	}
	// What /bin/sh makes of the expanded variable, one argument per line.
	out, err := exec.Command("/bin/sh", "-c", "printf '%s\\n' "+strings.ReplaceAll(cflags, "$$", "$")).Output()
	if err != nil {
		t.Fatal(err)
	}
	if args := strings.Split(strings.TrimSuffix(string(out), "\n"), "\n"); !slices.Contains(args, "-I"+inc) {
		t.Fatalf("shell arguments %q lack %q", args, "-I"+inc)
	}
	for _, want := range []string{"build src$ a/x.o: compile_c src$ a/x.c\n", "build ps4$ app: link_bin src$ a/x.o", "default ps4$ app\n"} {
		if !strings.Contains(text, want) {
			t.Errorf("build.ninja lacks %q:\n%s", want, text)
		}
	}
}

// A module that needs FreeType or FFmpeg is compiled, and its library looked for, only when the
// game imports one of its functions.
func TestLibraryModulesOnlyWhenImported(t *testing.T) {
	font, player, pad := "b/runtime/modules/libSceFont/ps4_font.c", "b/runtime/modules/libSceAvPlayer/ps4_avplayer.cpp", "b/runtime/modules/libScePad/ps4_pad.c"
	fontFt := "b/runtime/modules/libSceFontFt/ps4_font_ft.c" // needs no FreeType
	for _, c := range []struct {
		shims, want, leftOut []string
	}{
		{[]string{"shim_scePadRead"}, []string{fontFt, pad}, []string{"shim_sceAvPlayer", "shim_sceFont", "shim_FT_"}},
		{[]string{"shim_scePadRead", "shim_sceFontOpenFontFile"}, []string{font, fontFt, pad}, []string{"shim_sceAvPlayer", "shim_FT_"}},
		{[]string{"shim_sceAvPlayerInit"}, []string{player, fontFt, pad}, []string{"shim_sceFont", "shim_FT_"}},
	} {
		var imports []emitter.ImportSymbol
		for _, s := range c.shims {
			imports = append(imports, emitter.ImportSymbol{Shim: s})
		}
		if got, leftOut := dropUnusedLibraryModules([]string{font, player, fontFt, pad}, imports); !slices.Equal(got, c.want) || !slices.Equal(leftOut, c.leftOut) {
			t.Errorf("imports %v: sources %v, left out %v; want %v, %v", c.shims, got, leftOut, c.want, c.leftOut)
		}
	}
	if cflags, libs := freeTypeFor([]string{fontFt, pad}); cflags != nil || libs != nil {
		t.Errorf("FreeType without libSceFont: %v %v", cflags, libs)
	}
	if cflags, libs := ffmpegFor([]string{font, pad}); cflags != nil || libs != nil {
		t.Errorf("FFmpeg without libSceAvPlayer: %v %v", cflags, libs)
	}
}

// A build with a profile ends with an error when ninja is missing or fails, and never goes on without
// the profile. A build without one still compiles with clang directly.
func TestProfileNeedsNinja(t *testing.T) {
	if runtime.GOOS != "darwin" {
		t.Skip("macOS build path")
	}
	tool := func(name, script string) string {
		dir := t.TempDir()
		if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"+script+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
		return dir
	}
	clang := tool("clang", `touch "$CLANG_RAN"`)
	blocked := tool("ninja", "kill -9 $$")
	damaged := tool("ninja", "")
	if err := os.WriteFile(filepath.Join(damaged, "ninja"), []byte("\xcf\xfa\xed\xfe damaged"), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct{ name, path, profile, want string }{
		{"missing", clang, "p.profdata", "ninja: not found; the speed profile (-profile) needs ninja"},
		{"killed", blocked + ":" + clang, "p.profdata", "ninja: build failed (signal: killed); the speed profile (-profile) needs ninja"},
		{"cannot start", damaged + ":" + clang, "p.profdata", "exec format error); the speed profile (-profile) needs ninja"},
		{"no profile", clang, "", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			out := t.TempDir()
			ran := filepath.Join(out, "clang-ran")
			t.Setenv("CLANG_RAN", ran)
			t.Setenv("PATH", c.path+":/usr/bin:/bin") // no ninja in the last two
			src := filepath.Join(out, "runtime", "a.c")
			touch(t, src, 0o644)
			err := compileParallel(context.Background(), []string{src}, out, nil, filepath.Join(out, "ps4_app"), 1, "2", c.profile, false, false, nil)
			if c.want == "" {
				if err != nil || !fileExists(ran) {
					t.Errorf("without a profile: %v, clang ran: %v", err, fileExists(ran))
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Errorf("err = %v, want %q", err, c.want)
			}
			if fileExists(ran) {
				t.Error("clang was started without the profile")
			}
		})
	}
}

// The libraries an earlier ps4-recomp unpacked into the output directory go, the sources of a
// checkout stay.
func TestDropUnpacked3rdParty(t *testing.T) {
	unpacked := filepath.Join(t.TempDir(), "3rdparty")
	touch(t, filepath.Join(unpacked, "gcn-recompiler", "libgcn_recompiler.a"), 0o644)
	touch(t, filepath.Join(unpacked, "spirv-cross", "spirv_msl.hpp"), 0o644)
	checkout := filepath.Join(t.TempDir(), "3rdparty")
	touch(t, filepath.Join(checkout, "gcn-recompiler", "src", "a.cpp"), 0o644)
	for _, dir := range []string{unpacked, checkout, filepath.Join(t.TempDir(), "none")} {
		if err := dropUnpacked3rdParty(dir); err != nil {
			t.Fatal(err)
		}
	}
	if fileExists(unpacked) {
		t.Error("the libraries of the earlier build are still there")
	}
	if !fileExists(filepath.Join(checkout, "gcn-recompiler", "src", "a.cpp")) {
		t.Error("the sources of the checkout are gone")
	}
}
