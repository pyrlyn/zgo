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

type list struct {
	next  *list
	value point
}

type celsius float64

var origin = point{7, 8}

func show(words []string, l *list) (sum int) {
	warm := celsius(36.5)
	numbers := [3]int{1, 2, 3}
	for i, w := range words {
		x := i + len(w)
		{
			x := w + "!"
			println(x, sum) // The second breakpoint.
		}
		sum += x
	}
	add := func() { sum += numbers[1] }
	add()
	return sum + int(warm)
}

func main() {
	defer println("done")
	println(total(point{2, 3}))
	l := &list{value: origin}
	l.next = l
	println(show([]string{"a", "bcd"}, l))
	_, p, _ := nothing(l.value)
	println(p.x)
}

type empty struct{}

// LLVM crashed because of the variable without a size.
//
//go:noinline
func nothing(p point) (empty, point, empty) {
	var e empty
	return e, p, e
}
