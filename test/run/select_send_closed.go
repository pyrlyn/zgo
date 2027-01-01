// exit: 2
// stderr

// A `select` that waits to send panics when the channel is closed.
package main

func main() {
	c, other := make(chan *int), make(chan int)
	go close(c)
	select {
	case c <- new(int):
		println("sent")
	case <-other:
		println("received")
	}
}
