// exit: 2
// stderr

// Nothing can happen any more when the last timer is over.
package main

import _ "unsafe"

//go:linkname sleep time.Sleep
func sleep(ns int64)

func main() {
	c := make(chan int)
	for i := range 10 {
		go func() {
			sleep(int64(i) * 1000000)
			c <- i
		}()
	}
	sum := 0
	for range 10 {
		sum += <-c
	}
	println(sum)
	<-c
}
