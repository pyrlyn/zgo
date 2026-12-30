// stderr

// The order of initialization: packages after the ones that they import, the
// others by path, in a package the variables by what they depend on and then
// the functions init by file.
package main

import (
	"init_order/last"
	"init_order/unused"
)

// These come after d, in the order of the files if they depend on nothing.
var (
	a = trace("a", c+b)
	b = trace("b", d)
	c = f()
	x = trace("x", 1)
)

var _ = trace("blank", 0)

var one, two = pair()

func init() { println("main.go: init 1", a, b, c, d, x, y) }

func init() { println("main.go: init 2", one, two) }

func pair() (int, int) {
	println("pair")
	return x + 1, y + 1
}

func f() int {
	d++
	return trace("f", d)
}

func trace(name string, value int) int {
	println("main:", name, value)
	return value
}

func main() {
	println("main", last.Value, unused.Value, table[2].name, *pointer, structure.values[1])
}
