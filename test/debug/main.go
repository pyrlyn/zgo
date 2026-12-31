// A program for debuggers: test/debug/test.sh stops in it.
package main

type point struct{ x, y int }

type shape interface{ area(scale int) int }

func (p point) area(scale int) int {
	n := p.x * p.y * scale
	println("area", n) // The breakpoint.
	return n
}

func each(yield func(int) bool) {
	for i := range 2 {
		if !yield(i) {
			return
		}
	}
}

func apply[T any](x T, f func(T) int) int {
	return f(x)
}

func total(s shape) (sum int) {
	for i := range each {
		sum += apply(i, func(k int) int {
			return s.area(k + 1)
		})
	}
	return sum
}

func main() {
	defer println("done")
	println(total(point{2, 3}))
}
