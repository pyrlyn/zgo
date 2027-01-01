// exit: 2
// stderr

package main

// Everyone waits for something else.
func main() {
	var nothing chan string
	c := make(chan int)
	full := make(chan int, 1)
	full <- 1
	started := make(chan bool, 3)
	go func() {
		started <- true
		nothing <- "text"
	}()
	go func() {
		started <- true
		<-nothing
	}()
	go func() {
		started <- true
		full <- 2
	}()
	for range 3 {
		<-started
	}
	println(<-c)
}
