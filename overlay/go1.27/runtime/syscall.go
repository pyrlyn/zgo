package runtime

import _ "unsafe" // for go:linkname

// Package syscall calls entersyscall before a call of the system that can take
// long, and exitsyscall after it. In between, other goroutines can run with the
// processor.
//
//go:linkname entersyscall
func entersyscall() { beginCall() }

//go:linkname exitsyscall
func exitsyscall() { endCall() }

// runtime/sched/scheduler.zig has these.

//go:linkname beginCall zgo_begin_call
func beginCall()

//go:linkname endCall zgo_end_call
func endCall()
