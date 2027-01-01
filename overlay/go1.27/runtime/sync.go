// Copyright 2009 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package runtime

import "unsafe"

// atomic.Value does not want to lose its processor between two writes. If it does, those
// that read the value wait a bit longer.

//go:linkname procPin sync/atomic.runtime_procPin
func procPin() int { return 0 }

//go:linkname procUnpin sync/atomic.runtime_procUnpin
func procUnpin() {}

// cloneAny returns a map like the one in m.
//
//go:linkname cloneAny maps.clone
func cloneAny(m any) any {
	// The second word of an interface is the map.
	word := &(*[2]unsafe.Pointer)(unsafe.Pointer(&m))[1]
	*word = cloneMap(*word)
	return m
}

//go:linkname cloneMap zgo_map_clone
func cloneMap(m unsafe.Pointer) unsafe.Pointer
