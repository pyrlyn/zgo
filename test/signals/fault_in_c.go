// Calls a function of C with a bad address. Only zgo can build it.
package main

import (
	"runtime"
	_ "unsafe"
)

//go:linkname atoi atoi
func atoi(text uintptr) int32

func main() {
	defer func() { println("recovered", recover() != nil) }()
	go runtime.Gosched()
	println(atoi(8))
}
