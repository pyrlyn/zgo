// exit: 2
// stderr

package main

func main() {
	c := make(chan int, 1)
	c <- 1
	close(c)
	println(<-c)
	close(c)
}
