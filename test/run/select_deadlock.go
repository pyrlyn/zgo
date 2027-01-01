// exit: 2
// stderr

package main

func main() {
	c := make(chan int)
	var never chan int
	select {
	case <-c:
	case never <- 1:
	}
}
