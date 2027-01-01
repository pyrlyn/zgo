// Package overlay has the files that replace parts of the standard library of
// Go. docs/overlay.md says how.
package overlay

import "embed"

// Files has a directory for each version of Go, such as go1.27, with the
// directories of the packages in it.
//
//go:embed all:go1.27
var Files embed.FS
