// Copyright 2021 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package runtime

import "unsafe"

// Package internal/godebug has the following functions without code.

// godebugSetUpdate gives the settings of the environment to update.
//
//go:linkname godebugSetUpdate internal/godebug.setUpdate
func godebugSetUpdate(update func(defaults, env string)) {
	var env string
	name := "GODEBUG"
	getenv(&name, &env)
	update("", env)
}

//go:linkname godebugSetNewIncNonDefault internal/godebug.setNewIncNonDefault
func godebugSetNewIncNonDefault(newIncNonDefault func(string) func()) {
	// No setting changes what package runtime does.
}

//go:linkname godebugRegisterMetric internal/godebug.registerMetric
func godebugRegisterMetric(name string, read func() uint64) {
	// There are no metrics yet.
}

// write is for what package internal/godebug prints.
func write(fd uintptr, p unsafe.Pointer, n int32) int32 { return writeFile(int32(fd), p, int(n)) }

// runtime/entry.zig has the following functions.

//go:linkname getenv zgo_getenv
//go:noescape
func getenv(name, to *string)

//go:linkname writeFile zgo_write
//go:noescape
func writeFile(fd int32, p unsafe.Pointer, n int) int32
