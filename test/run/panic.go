// exit: 2
// stderr

// An uncaught panic runs the deferred calls and exits with code 2.
package main

var none []int

func main() {
	defer println("deferred call ran")
	println("before")
	_ = none[len(none)+1]
}
