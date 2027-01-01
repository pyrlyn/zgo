// exit: 2
// stderr

package main

func main() {
	c := make(chan string, 1)
	close(c)
	c <- "there is room"
}
