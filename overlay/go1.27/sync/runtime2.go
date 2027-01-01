// Copyright 2020 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package sync

import "sync/atomic"

// notifyList is the list of a Cond. runtime/sched/semaphore.zig of zgo has the same type.
type notifyList struct {
	// wait is the ticket of the next goroutine that waits.
	wait uint32
	// notify is the ticket of the next one to go on.
	notify uint32
}

func runtime_notifyListAdd(l *notifyList) uint32 { return atomic.AddUint32(&l.wait, 1) - 1 }
