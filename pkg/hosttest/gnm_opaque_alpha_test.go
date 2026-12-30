// SPDX-License-Identifier: GPL-2.0-or-later

package hosttest

import (
	"os/exec"
	"path/filepath"
	"testing"
)

// TestGnmOpaqueAlpha checks which color targets a translated pixel shader always writes with alpha 1.
func TestGnmOpaqueAlpha(t *testing.T) {
	if _, err := exec.LookPath("clang++"); err != nil {
		t.Skip("clang++ not found")
	}
	name := "gnm_opaque_alpha"
	bin := filepath.Join(t.TempDir(), name)
	cmd := exec.Command("clang++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
		"-I../runtime/modules/libSceGnmDriver",
		filepath.Join("testdata", name, "main.cpp"), "-o", bin)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("building %s: %v\n%s", name, err, out)
	}
	runHostCases(t, bin, []string{"one", "second-target", "variable", "expression", "no-alpha", "branch",
		"changed-in-branch", "early-exit", "whole-vector", "no-target"})
}
