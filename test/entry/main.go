// A program for zgo alone: it calls the runtime, which has no functions with
// these names in stock Go. The step "zgo build" of build.zig runs it.
package main

import _ "unsafe" // for go:linkname

//go:linkname argumentCount zgo_argument_count
func argumentCount() int

//go:linkname argument zgo_argument
func argument(i int, to *string)

func main() {
	println("hello, world")
	for i := 1; i < argumentCount(); i++ {
		var text string
		argument(i, &text)
		println(i, len(text), text)
	}
}
