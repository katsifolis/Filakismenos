//go:build darwin

// SPDX-License-Identifier: GPL-2.0-or-later

package hosttest

import "testing"

// TestCorePlacement runs testdata/core_placement/main.c: which threads PS4_EFFICIENCY_THREADS selects,
// their QoS class, that their sleeps stay exact and interruptible in that class, and that they are raised
// while a frame is overdue.
func TestCorePlacement(t *testing.T) {
	bin := buildHostC(t, "core_placement", "../runtime/kernel/threading/ps4_core_placement.c")
	runHostCases(t, bin, []string{"select", "sleep", "interrupt", "reuse", "overdue"})
}
