// Gives a bad address to a function that is not Go code. Only zgo can build it.
package main

import (
	"runtime"
	_ "unsafe"
)

//go:linkname countRunes zgo_count_runes
func countRunes(text, length uintptr) uint64

func main() {
	defer func() { println("recovered", recover() != nil) }()
	go runtime.Gosched()
	println(countRunes(8, 1))
}
