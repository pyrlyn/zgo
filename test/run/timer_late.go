// processors: 1
// stderr

// A goroutine that never waits does not keep timers waiting.
package main

import _ "unsafe"

//go:linkname sleep time.Sleep
func sleep(ns int64)

func main() {
	over := make(chan bool, 1)
	go func() {
		sleep(1000000)
		over <- true
	}()
	sleep(1)
	for n := 0; len(over) == 0; n++ {
		if n < 0 {
			println(n)
		}
	}
	println("over")
}
