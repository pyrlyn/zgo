// Package os has the function of Go's package os that the tests use, where no file exists.
package os

import "zgotest/fs"

// Open returns an error.
func Open(name string) (any, error) {
	return nil, &fs.PathError{Op: "open", Path: name, Err: fs.ErrNotExist}
}
