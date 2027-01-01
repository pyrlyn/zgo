// Stock Go would have these in assembly or in its runtime. zgo has to name those that the
// program needs.
package main

import _ "unsafe" // for go:linkname

//go:linkname missing runtime.noSuchFunction
func missing(int) int

//go:linkname other runtime.noSuchVariable
var other int

func main() { println(missing(1), other) }
