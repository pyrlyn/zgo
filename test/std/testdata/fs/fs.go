// Package fs has the errors of Go's package io/fs, which needs package time.
package fs

import "internal/oserror"

// The errors of files that the tests use.
var (
	ErrPermission = oserror.ErrPermission
	ErrNotExist   = oserror.ErrNotExist
)

// A PathError is an error of an operation with a file.
type PathError struct {
	Op, Path string
	Err      error
}

func (e *PathError) Error() string { return e.Op + " " + e.Path + ": " + e.Err.Error() }

func (e *PathError) Unwrap() error { return e.Err }

// Timeout reports whether the operation took too long.
func (e *PathError) Timeout() bool {
	t, ok := e.Err.(interface{ Timeout() bool })
	return ok && t.Timeout()
}
