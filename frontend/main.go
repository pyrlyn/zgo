// Command zgo-front loads and type-checks Go packages for the zgo backend.
//
// Loading packages is task T05. Until then it only reports its version.
package main

import (
	"fmt"
	"io"
	"os"
	"runtime"
)

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) != 1 || args[0] != "version" {
		fmt.Fprintln(stderr, "usage: zgo-front version")
		return 2
	}
	fmt.Fprintf(stdout, "zgo-front built with %s\n", runtime.Version())
	return 0
}
