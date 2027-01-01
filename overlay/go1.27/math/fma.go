// Copyright 2019 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package math

import _ "unsafe" // for go:linkname

// FMA returns x * y + z, computed with only one rounding.
// (That is, FMA returns the fused multiply-add of x, y, and z.)
func FMA(x, y, z float64) float64 { return fma(x, y, z) }

//go:linkname fma llvm.fma.f64
func fma(x, y, z float64) float64
