// Copyright 2023 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package chacha8rand

import _ "unsafe" // for go:linkname

// This is block, which only has assembly in stock Go.
//
//go:linkname blockNative internal/chacha8rand.block
func blockNative(seed *[4]uint64, blocks *[32]uint64, counter uint32) {
	block_generic(seed, blocks, counter)
}
