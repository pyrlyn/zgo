// exit: 2
// stderr

package main

func size() int { return -1 }

func main() {
	println("before")
	_ = make(chan int, size())
}
