// SPDX-License-Identifier: GPL-2.0-or-later

package hosttest

import "testing"

// TestGnmTextureCachePolicy runs testdata/gnm_texcache/main.c: which sampled textures the cache evicts.
func TestGnmTextureCachePolicy(t *testing.T) {
	bin := buildHostC(t, "gnm_texcache", "../runtime/modules/libSceGnmDriver/ps4_gnm_membudget.c")
	runHostCases(t, bin, []string{"count-over", "steady-state", "in-use", "bytes-over", "unlimited"})
}
