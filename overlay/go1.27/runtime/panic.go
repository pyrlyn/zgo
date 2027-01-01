// Copyright 2010 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package runtime

import "unsafe"

// An Error is a value with which the runtime panics.
type Error interface {
	error
	RuntimeError()
}

// The methods RuntimeError only mark the types.

// An errorString is the error for most of what the language forbids.
type errorString string

func (e errorString) Error() string { return "runtime error: " + string(e) }
func (errorString) RuntimeError()   {}

// A plainError has the whole text.
type plainError string

func (e plainError) Error() string { return string(e) }
func (plainError) RuntimeError()   {}

// A boundsError is the error for an index or a part of a slice.
type boundsError struct{ text string }

func (e boundsError) Error() string { return "runtime error: " + e.text }
func (boundsError) RuntimeError()   {}

// A TypeAssertionError says why a value does not have a type.
type TypeAssertionError struct{ text string }

func (e *TypeAssertionError) Error() string { return e.text }
func (*TypeAssertionError) RuntimeError()   {}

// A PanicNilError is the value of panic(nil).
type PanicNilError struct {
	_ [0]*PanicNilError // No other type can be converted to it.
}

func (*PanicNilError) Error() string { return "runtime error: panic called with nil argument" }
func (*PanicNilError) RuntimeError() {}

// Goexit ends the goroutine after its deferred calls. That of main has nothing that
// ends the program then.
func Goexit() { goexit() }

//go:linkname goexit zgo_goexit
func goexit()

// Package math/bits panics with these.
var (
	overflowError = error(errorString("integer overflow"))
	divideError   = error(errorString("integer divide by zero"))
)

// runtime/panic.zig calls the following functions, and has the same numbers.

//go:linkname makeError zgo_make_error
func makeError(kind int, text *byte, size int, to *any) {
	s := string(unsafe.Slice(text, size))
	switch kind {
	case 0:
		*to = errorString(s)
	case 1:
		*to = plainError(s)
	case 2:
		*to = boundsError{s}
	case 3:
		*to = &TypeAssertionError{s}
	case 4:
		*to = new(PanicNilError)
	}
}

// textOf finds out how the value of a panic describes itself. If that panics, the
// other value is in its place.
//
//go:linkname textOf zgo_text_of
func textOf(value *any, text *string) (kind int) {
	defer func() {
		if other := recover(); other != nil {
			*value = other
			kind = 2
		}
	}()
	switch v := (*value).(type) {
	case error:
		*text = v.Error()
	case interface{ String() string }:
		*text = v.String()
	default:
		return 0
	}
	return 1
}
