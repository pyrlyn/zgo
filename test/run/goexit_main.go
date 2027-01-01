// exit: 2
// stderr

// The main goroutine ends, but the program does not, until nothing can run any more.
package main

import "runtime"

func main() {
	defer println("deferred")
	runtime.Goexit()
}
