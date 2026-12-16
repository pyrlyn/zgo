// exit: 3
// stderr
// unsupported: zgo has no build command yet

// os.Exit must not run deferred calls, and output written before it must
// not be lost.
package main

import "os"

func main() {
	defer println("deferred call ran")
	os.Stdout.WriteString("to stdout\n")
	println("to stderr")
	os.Exit(3)
}
