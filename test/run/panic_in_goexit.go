// exit: 2
// stderr

// A deferred call panics after `runtime.Goexit` in the main goroutine.
package main

import "runtime"

func main() {
	defer func() { panic("in defer") }()
	runtime.Goexit()
}
