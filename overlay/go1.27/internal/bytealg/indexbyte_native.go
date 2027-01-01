// Copyright 2018 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package bytealg

import "unsafe"

func IndexByte(b []byte, c byte) int {
	return indexByte(unsafe.SliceData(b), len(b), int(c))
}

func IndexByteString(s string, c byte) int {
	return indexByte(unsafe.StringData(s), len(s), int(c))
}

//go:linkname indexByte zgo_index_byte
func indexByte(s *byte, n, c int) int
