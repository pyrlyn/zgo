// exit: 2
// stderr

// The names of methods, generic functions and wrappers in a trace that goes
// through two packages, at a level that inlines calls and at one that does not.
package main

import "example.com/trace.names/shapes.v2"

type side int

func (s side) Area() int { return shapes.Apply(func(x int) int { return x * int(s) }, 0) / int(s) }

type box struct{ *shapes.Square }

//go:noinline
func area(s shapes.Shape) int { return s.Area() }

var total = area(side(2))

func main() {
	println(total)
	println(area(box{&shapes.Square{Sides: []int{1}}}))
}
