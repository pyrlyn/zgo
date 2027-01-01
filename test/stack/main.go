// A program that needs more stack than there is, in the way that the number of its
// arguments selects.
package main

import _ "unsafe" // for go:linkname

//go:linkname arguments zgo_argument_count
func arguments() int

// Each call adds a small frame.
//
//go:noinline
func deep(n int) int {
	if n == 0 {
		return 0
	}
	return deep(n-1) + 1
}

// The stack ends in a function that calls another one each time.
//
//go:noinline
func even(n int) bool { return n == 0 || !odd(n-1) }

//go:noinline
func odd(n int) bool { return n != 0 && !even(n-1) }

type block [16 << 10]byte

// The frame is larger than the guard below the stack.
//
//go:noinline
func large(n int) byte {
	var a, b, c, d, e, f, g, h block
	for i, x := range []*block{&a, &b, &c, &d, &e, &f, &g, &h} {
		x[n%len(x)] = byte(i)
	}
	if n == 0 {
		return a[0]
	}
	return large(n-1) + h[n]
}

// Nothing in it has to be on the stack.
//
//go:noinline
func huge(n int) int {
	var all [64 << 20]byte
	all[n] = 7
	sum := 0
	for _, b := range all[n-1 : n+2] {
		sum += int(b)
	}
	return sum
}

var unlimited = 1 << 40

func main() {
	println(deep(50_000), huge(unlimited/(1<<20)))
	switch arguments() {
	case 2: // one argument
		println(deep(unlimited))
	case 3:
		println(even(unlimited))
	case 4:
		println(large(unlimited))
	case 5:
		println(deep(1_000_000))
	}
}
