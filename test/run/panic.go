// exit: 2
// unsupported: zgo has no build command yet

// An uncaught panic runs the deferred calls and exits with code 2. Its stderr
// holds a stack trace with addresses, so it is not compared.
package main

import "os"

func main() {
	defer os.Stdout.WriteString("deferred call ran\n")
	var values []int
	os.Stdout.WriteString("before\n")
	_ = values[len(os.Args)]
}
