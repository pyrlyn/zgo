// stderr

// Objects that can be on the stack, and those that look like it. test/objects has where zgo puts them.
package main

type node struct {
	next *node
	name string
	n    int
}

type shape interface{ area() int }

type square struct{ a, b int }

func (s *square) area() int { return s.a * s.b }

var global *node

var kept shape

func name(s string, n int) string { return s + string(rune('a'+n%26)) }

func sum(p *node) int {
	n := 0
	for ; p != nil; p = p.next {
		n += p.n + len(p.name)
	}
	return n
}

func keep(p *node) { global = p }

func same(p *node) *node { return p }

func link(p, next *node) { p.next = next }

// Nothing leaves the function.
//
//go:noinline
func chain(s string) int {
	a := &node{name: name(s, 1), n: 1}
	b := &node{next: a, name: name(s, 2), n: 2}
	c := &node{name: name(s, 3), n: 3}
	link(c, b)
	return sum(c) + len(same(c).next.next.name)
}

// The objects refer to each other.
//
//go:noinline
func ring(n int) int {
	a := &node{name: name("ring", n)}
	b := &node{name: name("ring", n+1), next: a}
	a.next = b
	return len(a.next.next.name)
}

//go:noinline
func result(n int) *node {
	if n == 0 {
		return same(&node{name: name("result", n)})
	}
	return &node{n: n, next: &node{name: name("next", n)}}
}

// Only the second object is there when the function ends.
//
//go:noinline
func part(n int) *node {
	p := &node{next: &node{name: name("part", n)}}
	return p.next
}

// Each round has new objects at the same place.
//
//go:noinline
func rounds(n int) int {
	sum := 0
	for i := range n {
		p := &node{n: i, name: name("round", i)}
		q := &node{next: p}
		if i%3 == 0 {
			continue
		}
		sum += q.next.n + len(q.next.name)
	}
	return sum
}

// Each round needs the object of the one before.
//
//go:noinline
func older(n int) int {
	last := &node{}
	sum := 0
	for i := range n {
		next := &node{n: i, name: name("older", i)}
		sum += last.n + len(last.name)
		last = next
	}
	return sum
}

//go:noinline
func either(n int) int {
	a := &node{name: name("either", n)}
	b := &node{name: name("or", n)}
	p := a
	if n%2 == 0 {
		p = b
	}
	p.name += "!"
	return len(a.name)*100 + len(b.name)
}

func apply(f func(int) int, n int) int { return f(n) }

//go:noinline
func closures(s string) int {
	count := 0
	p := &node{name: name(s, 4)}
	add := func(n int) int {
		count += n
		return count + len(p.name)
	}
	apply(add, 2)
	return apply(add, 3)
}

//go:noinline
func counter() func(int) int {
	count := &node{}
	return func(n int) int {
		count.n += n
		return count.n
	}
}

// What a method of an interface does is not known.
//
//go:noinline
func methods(n int) int {
	var s shape = &square{n, 2}
	if n > 2 {
		kept = s
	}
	return s.area()
}

//go:noinline
func slices(n int) int {
	names := []string{name("x", n), name("y", n), name("z", n)}
	numbers := make([]int, 4)
	for i, name := range names {
		numbers[i] = len(name) * n
	}
	numbers = append(numbers, n)
	names = append(names, "more")
	return numbers[1] + numbers[4] + len(names[3])
}

//go:noinline
func stored(n int) {
	keep(&node{n: n, name: name("kept", n)})
	global.next = &node{n: n + 1}
}

//go:noinline
func deep(n int) int {
	p := &node{n: n, name: name("deep", n)}
	if n == 0 {
		return p.n
	}
	return deep(n-1) + len(p.name)
}

func main() {
	println(chain("chain"), ring(3))
	println(result(0).name, result(2).next.name, part(5).name)
	println(rounds(10), older(10), either(1), either(2))
	f := counter()
	f(2)
	println(closures("closure"), f(3))
	println(methods(2), methods(3), kept.area())
	println(slices(7))
	stored(4)
	println(sum(global), global.name)
	println(deep(100))
}
