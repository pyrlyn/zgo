package runtime

import _ "unsafe" // for go:linkname

// Package internal/poll has the following functions without code. It keeps the result
// of pollOpen, which is not the address of an object.

//go:linkname pollServerInit internal/poll.runtime_pollServerInit
func pollServerInit() { pollStart() }

//go:linkname isPollServerDescriptor internal/poll.runtime_isPollServerDescriptor
func isPollServerDescriptor(fd uintptr) bool { return pollIsOwn(fd) != 0 }

//go:linkname pollOpen internal/poll.runtime_pollOpen
func pollOpen(fd uintptr) (descriptor uintptr, errno int) {
	descriptor = pollOpenFile(fd, &errno)
	return descriptor, errno
}

//go:linkname pollClose internal/poll.runtime_pollClose
func pollClose(descriptor uintptr) { pollCloseFile(descriptor) }

//go:linkname pollReset internal/poll.runtime_pollReset
func pollReset(descriptor uintptr, mode int) int { return pollResetFile(descriptor, mode) }

//go:linkname pollWait internal/poll.runtime_pollWait
func pollWait(descriptor uintptr, mode int) int { return pollWaitFile(descriptor, mode) }

//go:linkname pollWaitCanceled internal/poll.runtime_pollWaitCanceled
func pollWaitCanceled(descriptor uintptr, mode int) { pollWaitCanceledFile(descriptor, mode) }

//go:linkname pollSetDeadline internal/poll.runtime_pollSetDeadline
func pollSetDeadline(descriptor uintptr, d int64, mode int) { pollSetFileDeadline(descriptor, d, mode) }

//go:linkname pollUnblock internal/poll.runtime_pollUnblock
func pollUnblock(descriptor uintptr) { pollUnblockFile(descriptor) }

// runtime/netpoll/netpoll.zig has the following functions.

//go:linkname pollStart zgo_poll_start
func pollStart()

//go:linkname pollIsOwn zgo_poll_is_own
func pollIsOwn(fd uintptr) int

//go:linkname pollOpenFile zgo_poll_open
func pollOpenFile(fd uintptr, errno *int) uintptr

//go:linkname pollCloseFile zgo_poll_close
func pollCloseFile(descriptor uintptr)

//go:linkname pollResetFile zgo_poll_reset
func pollResetFile(descriptor uintptr, mode int) int

//go:linkname pollWaitFile zgo_poll_wait
func pollWaitFile(descriptor uintptr, mode int) int

//go:linkname pollWaitCanceledFile zgo_poll_wait_canceled
func pollWaitCanceledFile(descriptor uintptr, mode int)

//go:linkname pollSetFileDeadline zgo_poll_set_deadline
func pollSetFileDeadline(descriptor uintptr, d int64, mode int)

//go:linkname pollUnblockFile zgo_poll_unblock
func pollUnblockFile(descriptor uintptr)
