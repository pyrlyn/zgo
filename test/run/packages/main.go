// unsupported: zgo has no interface values yet, which os needs

// A program of two packages: the imported one is initialized first.
package main

import (
	"os"
	"packages/greet"
)

func init() {
	os.Stdout.WriteString("main: init\n")
}

func main() {
	greet.Hello()
}
