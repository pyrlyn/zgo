// Copyright 2009 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package runtime

import "unsafe"

// makeBytes returns a slice whose capacity is what an append would give. Stock Go does
// not set the bytes to zero, but no caller reads them before it writes them.
//
//go:linkname makeBytes internal/bytealg.MakeNoZero
func makeBytes(n int) []byte {
	bytes, capacity := newBytes(n)
	return unsafe.Slice(bytes, capacity)[:n]
}

//go:linkname newBytes zgo_make_bytes
func newBytes(n int) (*byte, int)
