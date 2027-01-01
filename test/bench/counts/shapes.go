// Calls methods of interfaces and functions in variables.
package main

type shape interface {
	area() int
	grow(by int) shape
}

type square struct{ side int }
type box struct{ a, b int }

func (s *square) area() int         { return s.side * s.side }
func (s *square) grow(by int) shape { return &square{s.side + by} }
func (b box) area() int             { return b.a * b.b }
func (b box) grow(by int) shape     { return box{b.a + by, b.b} }

func total(all []shape) int {
	sum := 0
	for _, s := range all {
		sum += s.area()
	}
	return sum
}

func apply(all []shape, f func(shape) shape) {
	for i, s := range all {
		all[i] = f(s)
	}
}

func main() {
	var all []shape
	for i := range 300 {
		if i%2 == 0 {
			all = append(all, &square{i})
		} else {
			all = append(all, box{i, 2})
		}
	}
	sum := 0
	for by := range 10 {
		apply(all, func(s shape) shape { return s.grow(by) })
		sum += total(all)
	}
	println(sum)
}
