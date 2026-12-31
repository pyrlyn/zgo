// exit: 2
// stderr

// The body of a range-over-func loop, its iterator, and a closure are functions
// of the trace.
package main

var none []int

func each(yield func(int) bool) {
	for i := range 3 {
		if !yield(i) {
			return
		}
	}
}

func total() (sum int) {
	for x := range each {
		for y := range each {
			if x+y > 2 {
				sum += none[x+y]
			}
		}
	}
	return sum
}

func main() {
	func() {
		println(total())
	}()
}
