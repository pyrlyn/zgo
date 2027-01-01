// Copyright 2018 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package bytealg

import "unsafe"

func Compare(a, b []byte) int {
	return int(compare(unsafe.SliceData(a), len(a), unsafe.SliceData(b), len(b)))
}

func CompareString(a, b string) int {
	return int(compare(unsafe.StringData(a), len(a), unsafe.StringData(b), len(b)))
}

//go:linkname compare zgo_compare_strings
func compare(a *byte, lenA int, b *byte, lenB int) int32
