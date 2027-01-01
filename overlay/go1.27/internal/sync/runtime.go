// Copyright 2024 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package sync

import "unsafe"

// runtime/sched/semaphore.zig of zgo has the functions without code.

//go:linkname acquire zgo_acquire
func acquire(s *uint32, first int32, reason uint32)

//go:linkname release zgo_release_semaphore
func release(s *uint32, handOff int32)

// waitsForMutex is why a goroutine waits, for stack traces. The overlay of package sync has
// the other reasons.
const waitsForMutex = 1

func number(b bool) int32 {
	if b {
		return 1
	}
	return 0
}

// runtime_SemacquireMutex waits until *s > 0 and then atomically decrements it. If lifo is
// true, the goroutine waits in front of the others. skipframes is only for profiles, which
// zgo does not have.
func runtime_SemacquireMutex(s *uint32, lifo bool, skipframes int) {
	acquire(s, number(lifo), waitsForMutex)
}

// runtime_Semrelease atomically increments *s and lets a goroutine go on that waits for
// it. If handoff is true, that one runs at once.
func runtime_Semrelease(s *uint32, handoff bool, skipframes int) { release(s, number(handoff)) }

func runtime_canSpin(i int) bool { return canSpin(i) != 0 }

//go:linkname canSpin zgo_can_spin
func canSpin(i int) int32

//go:linkname runtime_doSpin zgo_spin
func runtime_doSpin()

//go:linkname runtime_nanotime zgo_nanotime
func runtime_nanotime() int64

// throw ends the program.
func throw(s string) { fail(unsafe.StringData(s), len(s)) }

// fatal is throw for a mistake of the program.
func fatal(s string) { fail(unsafe.StringData(s), len(s)) }

//go:linkname fail zgo_fatal
func fail(text *byte, length int)
