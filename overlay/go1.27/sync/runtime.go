// Copyright 2012 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package sync

import "unsafe"

// runtime/sched/semaphore.zig of zgo has the functions without code. They know semaphores and
// lists by their address.

// Why a goroutine waits, for stack traces.
const (
	waitsForSemaphore = iota
	waitsForMutex
	waitsForRead
	waitsForWrite
	waitsForGroup
)

//go:linkname acquire zgo_acquire
func acquire(s *uint32, first int32, reason uint32)

//go:linkname release zgo_release_semaphore
func release(s *uint32, handOff int32)

func number(b bool) int32 {
	if b {
		return 1
	}
	return 0
}

// runtime_Semacquire waits until *s > 0 and then atomically decrements it.
func runtime_Semacquire(s *uint32) { acquire(s, 0, waitsForSemaphore) }

func runtime_SemacquireWaitGroup(s *uint32, synctestDurable bool) { acquire(s, 0, waitsForGroup) }

// If lifo is true, the goroutine waits in front of the others. skipframes is only
// for profiles, which zgo does not have.
func runtime_SemacquireRWMutexR(s *uint32, lifo bool, skipframes int) {
	acquire(s, number(lifo), waitsForRead)
}

func runtime_SemacquireRWMutex(s *uint32, lifo bool, skipframes int) {
	acquire(s, number(lifo), waitsForWrite)
}

// runtime_Semrelease atomically increments *s and lets a goroutine go on that waits for
// it. If handoff is true, that one runs at once.
func runtime_Semrelease(s *uint32, handoff bool, skipframes int) { release(s, number(handoff)) }

// runtime_notifyListWait waits for a notification if none has been sent since runtime_notifyListAdd.
func runtime_notifyListWait(l *notifyList, t uint32) { waitForNote(l, t) }

//go:linkname waitForNote zgo_wait_for_note
func waitForNote(l *notifyList, t uint32)

//go:linkname runtime_notifyListNotifyAll zgo_notify_all
func runtime_notifyListNotifyAll(l *notifyList)

//go:linkname runtime_notifyListNotifyOne zgo_notify_one
func runtime_notifyListNotifyOne(l *notifyList)

// throw ends the program.
func throw(s string) { fail(unsafe.StringData(s), len(s)) }

// fatal is throw for a mistake of the program.
func fatal(s string) { fail(unsafe.StringData(s), len(s)) }

//go:linkname fail zgo_fatal
func fail(text *byte, length int)
