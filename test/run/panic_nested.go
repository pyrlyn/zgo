// exit: 2
// stderr

// Every kind of value in a chain of panics that nothing recovers.
package main

type E struct{ s string }

func (e E) Error() string { return "E:" + e.s + "\nline" }

type S int

func (s S) String() string { return "S!" }

type K string
type F float64
type P struct{ x, y int }

func a() {
	defer func() { panic(P{1, 2}.x) }()
	defer func() { panic(F(1.5)) }()
	defer func() { panic(K("k\nl")) }()
	defer func() { panic(S(3)) }()
	defer func() { recover(); panic(&E{"q"}) }()
	panic(E{"p"})
}
func main() { a() }
