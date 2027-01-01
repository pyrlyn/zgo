// cyclic

// Function values: closures, functions, method values and method expressions.
package main

import (
	"closures/other"
	"unsafe"
)

type table [40]int

type pair struct {
	name string
	n    int
}

func (p pair) Name(prefix string) string { return prefix + p.name }
func (p pair) Table() (t table, err bool) {
	t[p.n] = p.n
	return t, true
}
func (p *pair) Add(n int) int {
	p.n += n
	return p.n
}

type outer struct {
	*pair
	inner struct{ pair }
}

type number float64

func (n number) Half() number { return n / 2 }

type operation func(x, y int) int

func (o operation) twice(x, y int) int { return o(o(x, y), y) }

func add(x, y int) int             { return x + y }
func apply(o operation, x int) int { return o(x, 10) }

func sum(first int, more ...int) int {
	for _, x := range more {
		first += x
	}
	return first
}

func identity[T any](x T) T { return x }

func compose[A, B, C any](f func(A) B, g func(B) C) func(A) C {
	return func(x A) C { return g(f(x)) }
}

func counter() (next func() int, reset func(int)) {
	n := 0
	next = func() int { n++; return n }
	reset = func(to int) { n = to }
	return
}

var operations = []struct {
	name string
	run  operation
}{
	{"add", add},
	{"sub", func(x, y int) int { return x - y }},
	{"mul", operation(func(x, y int) int { return x * y })},
	{"none", nil},
}

var hook func(string)

// Variables of loops are new in each iteration.
func loops() (fs []func() int) {
	for i := 0; i < 4; i++ {
		fs = append(fs, func() int { i += 10; return i })
		if i == 1 {
			i++
		}
	}
	for i, s := range []string{"a", "bc"} {
		fs = append(fs, func() int { return 100*i + len(s) })
	}
	for i := range 3 {
		fs = append(fs, func() int { i++; return i })
	}
	shared := 0
	for shared = range 3 {
		fs = append(fs, func() int { return shared })
	}
	return fs
}

func captures() {
	i8, f, s := int8(-3), float32(1.5), "text"
	c, b, bs := complex(1, -2), true, []byte("xyz")
	t := table{3: 4}
	var empty struct{}
	var any any
	p := &pair{"p", 1}
	show := func() {
		println(i8, f, s, c, b, len(bs), bs[2], t[3], empty == struct{}{}, any == nil, p.n)
	}
	show()
	i8, f, s, c, b, bs, t[3], p = 7, 2.5, "other", 3, false, bs[:1:1], 9, &pair{"q", 2}
	bs = append(bs, 'a', 'b')
	show()
}

func main() {
	next, reset := counter()
	second, _ := counter()
	println(next(), next(), second(), next())
	reset(40)
	println(next(), second())

	for _, f := range loops() {
		println(f(), f())
	}
	captures()

	for _, o := range operations {
		if o.run == nil {
			println(o.name, "is nil")
			continue
		}
		println(o.name, o.run(7, 3), apply(o.run, 2), o.run.twice(5, 2))
	}

	var factorial func(n int) int
	factorial = func(n int) int {
		if n < 2 {
			return 1
		}
		return n * factorial(n-1)
	}
	println(factorial(10))

	p := &pair{"first", 3}
	name, grow, all := p.Name, p.Add, p.Table
	*p = pair{"second", 5}
	println(name("the "), p.Name("the "), grow(2), p.n)
	t, ok := all()
	println(t[3], t[5], ok)
	println(pair.Name(*p, "a "), (*pair).Name(p, "b "), (*pair).Add(p, 1))

	o := outer{pair: p}
	o.inner.name = "inner"
	promoted, inside := o.Add, o.inner.Name
	o.pair = &pair{}
	o.inner.name = "changed"
	println(promoted(10), o.n, inside(""), (*outer).Name(&o, "<"))
	println(outer.Add(outer{pair: p}, 1))
	println(number(5).Half(), number.Half(3), compose(number.Half, number.Half)(8))

	println(sum(1), sum(1, 2, 3))
	variadic := sum
	println(variadic(1), variadic(1, 2, 3), variadic(1, []int{4, 5}...))
	println(compose(func(s string) int { return len(s) }, identity[int])("four"))
	println(func(x int) int { return x * x }(9))

	ns := []int{1, 2}
	other.Twice(ns)
	other.Each(ns, other.Double)
	println(ns[0], ns[1])

	println(hook == nil, unsafe.Sizeof(hook))
	hook = func(s string) { println("hook", s) }
	println(hook != nil)
	hook("called")
	hook = nil
	defaultHook := func(string) {}
	if hook == nil {
		hook = defaultHook
	}
	hook("nothing")
}
