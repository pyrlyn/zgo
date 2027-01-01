// Copyright 2024 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

// Package synctest provides support for testing concurrent code.
//
// zgo has no bubbles yet, so no goroutine is in one.
package synctest

// Run executes f in a new bubble.
func Run(f func()) { panic("testing/synctest is not supported by zgo yet") }

// Wait waits for the other goroutines of a bubble.
func Wait() { panic("goroutine is not in a bubble") }

// IsInBubble reports whether the current goroutine is in a bubble.
func IsInBubble() bool { return false }

// Association is the state of a pointer's bubble association.
type Association int

const (
	Unbubbled     = Association(iota) // not associated with any bubble
	CurrentBubble                     // associated with the current bubble
	OtherBubble                       // associated with a different bubble
)

// Associate attempts to associate p with the current bubble.
// It returns the new association status of p.
func Associate[T any](p *T) Association { return Unbubbled }

// Disassociate disassociates p from any bubble.
func Disassociate[T any](p *T) {}

// IsAssociated reports whether p is associated with the current bubble.
func IsAssociated[T any](p *T) bool { return false }

// A Bubble is a synctest bubble.
//
// Not a public API. Used by syscall/js to propagate bubble membership through syscalls.
type Bubble struct{}

// Acquire returns a reference to the current goroutine's bubble.
// The bubble will not become idle until Release is called.
func Acquire() *Bubble { return nil }

// Release releases the reference to the bubble,
// allowing it to become idle again.
func (b *Bubble) Release() {}

// Run executes f in the bubble.
// The current goroutine must not be part of a bubble.
func (b *Bubble) Run(f func()) { f() }
