// exit: 2
// stderr

package main

func main() {
	c := make(chan *int)
	go func() {
		for range 1000 {
			yield()
		}
		close(c)
	}()
	c <- new(int)
}

func yield() {
	done := make(chan bool)
	go func() { done <- true }()
	<-done
}
