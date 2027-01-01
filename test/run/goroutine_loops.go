// processors: 1
// stderr

// A loop or a recursion without an end must not keep the only processor.
package main

var (
	started [8]bool
	total   int
	change  func(int) int
)

// The compiler of Go leaves out a store in front of a loop that does not end.
//
//go:noinline
func start(i int) { started[i] = true }

func even(n int) bool {
	return n == 0 || odd(n-1)
}

func odd(n int) bool {
	return n != 0 && even(n-1)
}

func main() {
	change = func(i int) int { return i + 1 }
	go func() {
		start(0)
		for {
		}
	}()
	go func() {
		start(1)
	again:
		total++
		goto again
	}()
	go func() {
		start(2)
		for i := 0; ; i++ {
			for j := 0; j < 1000000; j++ {
				if j == i {
					continue
				}
				total ^= j
			}
		}
	}()
	go func() {
		start(3)
		for {
			even(1000)
		}
	}()
	go func() {
		start(4)
		for i := 0; i >= 0; i = change(i) & 255 {
		}
	}()
	go func() {
		start(5)
		var list []*int
		for {
			list = append(list[:len(list)/2], new(int), &total)
		}
	}()
	go func() {
		start(6)
		// These take turns too.
		go func() { start(7) }()
		for !started[7] {
		}
	}()
	for _, s := range &started {
		for !s {
			s = started[0] && started[1] && started[2] && started[3] &&
				started[4] && started[5] && started[6] && started[7]
		}
	}
	// The others end with this one.
	println("end")
}
