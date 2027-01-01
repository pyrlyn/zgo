// Copyright 2016 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package reflectlite

import "unsafe"

// Swapper returns a function that swaps two elements of a slice.
//
// The number of references to an object stays the same, so this swaps only bytes.
func Swapper(slice any) func(i, j int) {
	v := ValueOf(slice)
	if v.Kind() != Slice {
		panic(&ValueError{"Swapper", v.Kind()})
	}
	switch size := v.typ.Elem().Size(); size {
	case 1:
		return swapper[uint8](v)
	case 2:
		return swapper[uint16](v)
	case 4:
		return swapper[uint32](v)
	case 8:
		return swapper[uint64](v)
	case 16:
		return swapper[[2]uint64](v)
	case 24:
		return swapper[[3]uint64](v)
	default:
		all := unsafe.Slice((*byte)(*(*unsafe.Pointer)(v.ptr)), uintptr(v.Len())*size)
		n := v.Len()
		return func(i, j int) {
			if uint(i) >= uint(n) || uint(j) >= uint(n) {
				panic("reflect: slice index out of range")
			}
			a := all[uintptr(i)*size:][:size]
			b := all[uintptr(j)*size:][:size]
			for k := range a {
				a[k], b[k] = b[k], a[k]
			}
		}
	}
}

func swapper[T any](v Value) func(i, j int) {
	all := *(*[]T)(v.ptr)
	if len(all) < 2 {
		return func(i, j int) {
			if i != 0 || j != 0 || len(all) == 0 {
				panic("reflect: slice index out of range")
			}
		}
	}
	return func(i, j int) { all[i], all[j] = all[j], all[i] }
}
