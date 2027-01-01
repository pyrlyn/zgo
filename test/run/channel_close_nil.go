// exit: 2
// stderr

package main

func main() {
	var c chan int
	println("before")
	close(c)
}
