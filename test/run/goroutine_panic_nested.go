// exit: 2
// stderr

// A goroutine panics in the deferred call of a panic, with calls in between.
package main

func g(n int) {
	if n == 0 {
		var s []int
		_ = s[n+5]
	}
	g(n - 1)
}
func main() {
	c := make(chan int)
	go func() {
		defer func() {
			defer func() { panic("nested") }()
			g(3)
		}()
		g(2)
	}()
	<-c
}
