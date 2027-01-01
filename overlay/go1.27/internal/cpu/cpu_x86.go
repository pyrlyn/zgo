// Copyright 2017 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

//go:build amd64

package cpu

const CacheLinePadSize = 64

// doinit finds no feature of the processor. Only assembly would use one.
func doinit() {}

// Name returns an empty string, because the name is not known.
func Name() string { return "" }
