// stderr

// Which calls of `recover` give a value, what functions return after a panic, and panics
// that replace others.
package main

type I interface{ M(string) }
type V struct{ n int }

func (v V) M(s string)  { println(s, v.n, recover() != nil) }
func (p *V) P(s string) { println(s, p.n, recover() != nil) }

type W struct{ V }

func try(name string, f func()) {
	defer func() {
		if r := recover(); r != nil {
			println(name, "passed on")
		} else {
			println(name, "fine")
		}
	}()
	f()
}

func helper() any        { return recover() }
func direct()            { println("direct", recover() != nil) }
func named() (r any)     { defer func() { r = recover() }(); panic(7) }
func generic[T any](x T) { println("generic", recover() != nil); _ = x }

func seq(yield func(int) bool) {
	for i := range 3 {
		if !yield(i) {
			return
		}
	}
}

func inLoop() {
	defer func() {
		for i := range seq {
			if i == 1 {
				println("in loop", recover() != nil)
			}
		}
	}()
	panic("loop")
}

func deferInLoop() {
	for i := range seq {
		defer func() { println("deferred in loop", i, recover() != nil) }()
	}
	panic("loop")
}

func panicInLoop() (r int) {
	defer func() { println("body", recover().(string)); r = 5 }()
	for i := range seq {
		if i == 1 {
			panic("body")
		}
	}
	return 1
}

func deep(n int) {
	if n == 0 {
		panic("deep")
	}
	s := make([]int, n)
	defer func() { s[0]++ }()
	deep(n - 1)
}

func multiple() (a, b string) {
	a, b = "a", "b"
	defer func() { recover(); b += "!" }()
	defer func() { a += "?" }()
	var m []int
	_ = m[len(a)]
	return "x", "y"
}

func twice() {
	defer func() { println("second", recover() != nil) }()
	defer func() { println("first", recover() != nil, recover() != nil) }()
	panic("twice")
}

func replaced() {
	defer func() { println(recover().(string)) }()
	defer func() { panic("new") }()
	panic("old")
}

func again() {
	defer func() { println(recover().(string)) }()
	defer func() { r := recover(); panic(r.(string) + "+") }()
	panic("one")
}

func inner() {
	defer func() { println("outer", recover().(string)) }()
	defer func() {
		defer func() { println("inner", recover().(string)) }()
		panic("two")
	}()
	panic("one")
}

func main() {
	try("helper", func() { defer func() { println(helper() != nil) }(); panic(1) })
	try("direct", func() { defer direct(); panic(1) })
	try("builtin", func() { defer recover(); panic(1) })
	try("method", func() { defer V{1}.M("method"); panic(1) })
	try("pointer", func() { defer (&V{2}).M("pointer"); panic(1) })
	try("interface", func() { var i I = V{3}; defer i.M("interface"); panic(1) })
	try("interface pointer", func() { var i I = &V{4}; defer i.M("interface pointer"); panic(1) })
	try("embedded", func() { var i I = W{V{5}}; defer i.M("embedded"); panic(1) })
	try("embedded pointer", func() { w := &W{V{6}}; defer w.P("embedded pointer"); panic(1) })
	try("method value", func() { f := V{7}.M; defer f("method value"); panic(1) })
	try("method expression", func() { f := V.M; defer f(V{8}, "method expression"); panic(1) })
	try("interface method expression", func() { f := I.M; defer f(V{9}, "interface method expression"); panic(1) })
	try("generic", func() { defer generic(5); panic(1) })
	try("generic value", func() { f := generic[string]; defer f("x"); panic(1) })
	try("loop", inLoop)
	try("defer in loop", deferInLoop)
	println(panicInLoop())
	try("deep", func() { deep(200) })
	a, b := multiple()
	println(a, b)
	twice()
	replaced()
	again()
	inner()
	println(named().(int))
	try("nil func", func() { var f func(); f() })
	try("nil deferred", func() { var f func(); defer f(); println("before") })
	try("nil any", func() { panic(nil) })
	println("no panic", recover() == nil)
}
