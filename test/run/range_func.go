// stderr

// Loops over functions, with every way to leave the body.
package main

func count(n int) func(func(int) bool) {
	return func(yield func(int) bool) {
		for i := range n {
			if !yield(i) {
				println("  left", n, "at", i)
				return
			}
		}
		println("  end of", n)
	}
}

func pairs(m []string) func(func(int, string) bool) {
	return func(yield func(int, string) bool) {
		for i, s := range m {
			if !yield(i, s) {
				return
			}
		}
	}
}

func three(yield func() bool) {
	for i := 0; i < 3 && yield(); i++ {
	}
}

type sequence[T any] func(yield func(T) bool)

func filter[T any](s sequence[T], keep func(T) bool) sequence[T] {
	return func(yield func(T) bool) {
		for x := range s {
			if keep(x) && !yield(x) {
				return
			}
		}
	}
}

type tree struct {
	left, right *tree
	value       int
}

func (t *tree) All(yield func(int) bool) { t.push(yield) }

func (t *tree) push(yield func(int) bool) bool {
	return t == nil || t.left.push(yield) && yield(t.value) && t.right.push(yield)
}

func find(n int) (x, y int, err string) {
	err = "found"
	for x = range count(10) {
		for y := range count(x) {
			if x*y == n {
				return x, y, err
			}
		}
	}
	return -1, -1, "none"
}

func labels() (trace int) {
outer:
	for i := range count(5) {
	middle:
		for j := range 5 {
			for k := range count(5) {
				trace = trace*3 + 1
				switch {
				case k == 0:
					continue
				case i == 0:
					continue outer
				case i == 1 && j == 1:
					break middle
				case i == 1:
					continue middle
				case i == 2 && k == 2:
					break
				case i == 3 && j == 1:
					break outer
				case i == 3 && k == 3:
					goto next
				}
				if k == 4 {
					break
				}
			}
			trace++
		next:
		}
		trace *= 2
	}
	for range count(3) {
		for range three {
			trace++
			goto end
		}
	}
end:
	return trace
}

func main() {
	x, y, err := find(12)
	println(x, y, err)
	x, y, err = find(1000)
	println(x, y, err)
	println(labels())

	// The variables are new in each iteration.
	var fs []func() int
	for i := range count(3) {
		fs = append(fs, func() int { i += 10; return i })
	}
	var shared int
	for shared = range count(3) {
		fs = append(fs, func() int { return shared })
	}
	for _, f := range fs {
		println(f(), f())
	}

	for i, s := range pairs([]string{"a", "bc", "def"}) {
		println(i, s)
	}
	n := 0
	for range three {
		n++
	}
	for range pairs(nil) {
		n = -1
	}
	println(n)

	even := func(n int) bool { return n%2 == 0 }
	for n := range filter(sequence[int](count(20)), even) {
		if n > 7 {
			break
		}
		println(n)
	}

	root := &tree{&tree{nil, &tree{value: 2}, 1}, &tree{value: 5}, 3}
	for n := range root.All {
		if n == 5 {
			continue
		}
		println(n)
	}
}
