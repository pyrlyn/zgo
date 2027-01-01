// stderr

// Deferred calls on the normal way out of a function: their order, when their
// operands are evaluated, and what they change.
package main

type point struct {
	x, y int
	name string
}

func (p point) show(s string)   { println("  ", s, p.x, p.y, p.name) }
func (p *point) move(x, y int)  { p.x += x; p.y += y }
func (p *point) report() string { println("  ", p.name, "at", p.x, p.y); return p.name }

type shower interface{ show(string) }

func trace(s string) string {
	println("   enter", s)
	return s
}

func leave(s string) { println("   leave", s) }

func several() {
	defer leave(trace("a"))
	defer leave(trace("b"))
	defer println("   println", 1, 2.5, true, "text")
	println("   body")
}

// The operands keep the values that they have at the statement.
func operands() {
	x, s, p := 1, []int{1, 2, 3}, point{1, 2, "copied"}
	var i shower = p
	f := func(n int) { println("   first function", n) }
	defer println("   x", x, len(s), s[0])
	defer p.show("value")
	defer i.show("interface")
	defer p.report()
	defer f(x)
	defer copy(s, []int{7})
	defer func() { println("   captured", x, len(s), s[0], p.x) }()
	x, s[0], p.x = 10, 20, 30
	i = point{5, 6, "other"}
	f = func(n int) { println("   second function", n) }
	f(x)
	i.show("now")
}

func conditional(a, b, c bool) (n int) {
	if a {
		defer func() { n = n*10 + 1 }()
	}
	if b {
		defer func() { n = n*10 + 2 }()
		if c {
			return 5
		}
	} else if c {
		defer func(by int) { n = n*10 + by }(n + 3)
	}
	defer func() { n *= 2 }()
	return 7
}

func loop(n int) (sum int) {
	defer println("   before the loop", n)
	for i := range n {
		defer func(double int) {
			println("   iteration", i, double)
			sum = sum*3 + i
		}(2 * i)
		if i%2 == 1 {
			defer leave("odd")
		}
	}
	defer println("   after the loop")
	return 1
}

// A loop without a `for`, with two ways into it.
func jumps(n int, inside bool) {
	if inside {
		goto second
	}
first:
	defer println("   first", n)
	n--
second:
	defer println("   second", n)
	n--
	if n > 0 {
		goto first
	}
}

func named() (a int, s string, p *point) {
	defer func() {
		a++
		s += " changed"
		p = &point{a, 0, s}
	}()
	return 41, "result", nil
}

func unnamed() int {
	a := 1
	defer func() { a = 2 }()
	return a
}

func shadowed() (err string) {
	defer func() {
		if err != "" {
			err = "wrapped " + err
		}
	}()
	if err := trace("inner"); err != "" {
		return err
	}
	return
}

func pointers() string {
	p := &point{1, 1, "p"}
	defer p.report()
	defer p.move(10, 10)
	q := p
	defer q.move(5, 5)
	p = &point{0, 0, "replaced"}
	return p.name
}

// A deferred call that defers.
func nested(depth int) {
	defer func() {
		defer println("   inner", depth)
		if depth > 0 {
			nested(depth - 1)
		}
	}()
	defer println("   outer", depth)
}

type large struct {
	numbers [40]int
	text    string
}

func (l large) sum() {
	n := 0
	for _, x := range l.numbers {
		n += x
	}
	println("   sum", n, l.text)
}

func largeOperands() {
	var l large
	for i := range l.numbers {
		l.numbers[i] = i
	}
	l.text = "at the statement"
	defer l.sum()
	defer func(l large) { l.sum() }(l)
	l.numbers[0], l.text = 1000, "later"
	for i := range 2 {
		l.numbers[1] = i
		defer l.sum()
	}
}

func generic[T any](values ...T) (last T) {
	for _, v := range values {
		defer func() { last = v }()
	}
	defer func(v T) { last = v }(values[0])
	return
}

func each(yield func(int) bool) {
	defer println("   iterator ends")
	for i := range 4 {
		defer println("   iterator", i)
		if !yield(i) {
			return
		}
	}
}

// The calls of the bodies are those of this function, among its own.
func inBodies() (n int) {
	defer println("   first")
	for i := range each {
		defer func() {
			println("   body", i)
			n = n*10 + i
		}()
		for j := range each {
			defer println("   inner body", i, j)
			if j == 1 {
				break
			}
		}
		if i == 2 {
			return 9
		}
	}
	defer println("   not here")
	return 0
}

func onlyInBody() {
	for i := range each {
		defer println("   only", i)
	}
	println("   after the loop")
}

// Many of them, which are in the heap.
func many(n int) (sum int) {
	for i := range n {
		defer func() { sum += i }()
	}
	return 0
}

func ways(n int) {
	defer println("   always", n)
	switch n {
	case 0:
		return
	case 1:
		defer println("   one")
		return
	case 2:
		defer println("   two")
		fallthrough
	case 3:
		defer println("   three")
	default:
		for {
			defer println("   once")
			return
		}
	}
	println("   end")
}

var global = 1

func initialized() int {
	defer func() { global++ }()
	return global
}

var before = initialized()

func main() {
	println("several")
	several()
	println("operands")
	operands()
	println("conditional")
	for i := range 8 {
		println("  ", conditional(i&1 != 0, i&2 != 0, i&4 != 0))
	}
	println("loop")
	println("  ", loop(4), loop(0))
	println("jumps")
	jumps(4, false)
	jumps(4, true)
	println("results")
	a, s, p := named()
	println("  ", a, s, p.x, p.name)
	println("  ", unnamed(), shadowed(), pointers())
	println("nested")
	nested(2)
	println("large")
	largeOperands()
	println("generic")
	println("  ", generic(1, 2, 3), generic("a", "b"))
	println("bodies")
	println("  ", inBodies())
	onlyInBody()
	println("many")
	println("  ", many(100000))
	println("ways")
	for n := range 5 {
		ways(n)
	}
	println("global", before, global)
}
