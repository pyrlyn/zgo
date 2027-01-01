// Copyright 2021 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package math

import _ "unsafe" // for go:linkname

const haveArchFloor = true

//go:linkname archFloor llvm.floor.f64
func archFloor(x float64) float64

const haveArchCeil = true

//go:linkname archCeil llvm.ceil.f64
func archCeil(x float64) float64

const haveArchTrunc = true

//go:linkname archTrunc llvm.trunc.f64
func archTrunc(x float64) float64
