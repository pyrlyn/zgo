// processors: 1
// stderr

// Another goroutine runs while one is in a call of the system.
package main

import _ "unsafe"

//go:linkname entersyscall runtime.entersyscall
func entersyscall()

//go:linkname exitsyscall runtime.exitsyscall
func exitsyscall()

//go:linkname nanotime runtime.nanotime
func nanotime() int64

func main() {
	times := make(chan int64, 1)
	go func() { times <- nanotime() }()
	entersyscall()
	end := nanotime() + 100_000_000
	for nanotime() < end {
	}
	exitsyscall()
	println(<-times < end)

	// The goroutine keeps its processor in a short one.
	for range 1000 {
		entersyscall()
		exitsyscall()
	}
	println("end")
}
