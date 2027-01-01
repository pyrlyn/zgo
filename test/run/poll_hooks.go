// stderr

// What package internal/poll needs of package runtime. test/network has sockets.
package main

import _ "unsafe"

//go:linkname serverInit internal/poll.runtime_pollServerInit
func serverInit()

//go:linkname isServerDescriptor internal/poll.runtime_isPollServerDescriptor
func isServerDescriptor(fd uintptr) bool

//go:linkname open internal/poll.runtime_pollOpen
func open(fd uintptr) (uintptr, int)

func main() {
	serverInit()
	serverInit()
	d, errno := open(1 << 20)
	println(d == 0, errno)
	println(isServerDescriptor(0), isServerDescriptor(1<<40))
}
