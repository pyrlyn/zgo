// Copyright 2023 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package runtime

import _ "unsafe" // for go:linkname

// Other packages use the following functions by their names.

// rand returns a random number.
//
//go:linkname rand
func rand() uint64 { return random() }

// randn is like rand() % n, but faster.
//
//go:linkname randn
func randn(n uint32) uint32 { return uint32(uint64(uint32(random())) * uint64(n) >> 32) }

//go:linkname random zgo_random
func random() uint64
