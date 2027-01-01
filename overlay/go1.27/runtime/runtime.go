// Copyright 2009 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

// Package runtime is what programs see of zgo's runtime, which is not written in
// Go. It has all that is exported in stock Go, but only some of the functions have
// code.
package runtime

import (
	"internal/goarch"
	"internal/goos"
)

// Compiler is the same as the build tag of the compiler.
const Compiler = "gc"

// GOOS and GOARCH say for what the program was compiled.
const (
	GOOS   string = goos.GOOS
	GOARCH string = goarch.GOARCH
)

// Version returns the version of the standard library.
func Version() string { return version }

// KeepAlive keeps x until the call.
func KeepAlive(x any) {
	// The caller has a reference to x until this returns.
}

// A Pinner keeps objects for C. Objects of zgo never move.
type Pinner struct {
	*pinner
}

type pinner struct {
	pointers []any
}

// Pin keeps the object until Unpin.
func (p *Pinner) Pin(pointer any) {
	if p.pinner == nil {
		p.pinner = new(pinner)
	}
	p.pointers = append(p.pointers, pointer)
}

// Unpin lets all objects go.
func (p *Pinner) Unpin() { p.pinner = nil }

// An Error is a value with which the runtime panics.
type Error interface {
	error
	RuntimeError()
}

// A PanicNilError is the value of panic(nil).
type PanicNilError struct {
	_ [0]*PanicNilError // No other type can be converted to it.
}

func (*PanicNilError) Error() string { return "runtime error: panic called with nil argument" }
func (*PanicNilError) RuntimeError() {
	// It only marks the type.
}
