// Uses an address that is not nil, and nothing is there. No program recovers from that.
package main

import "unsafe"

func main() {
	defer func() { println("recovered", recover() != nil) }()
	println(load(0x123456789000))
}

//go:noinline
func load(address uintptr) int {
	return **(**int)(unsafe.Pointer(&address))
}
