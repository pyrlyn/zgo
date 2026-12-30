// unsupported: zgo has no build command yet

// A range over an array with at most one variable does not evaluate its
// operand if the length is a constant, so nil pointers and bad indices do not
// panic. go/ssa evaluates it (docs/go-ssa-audit.md).
package main

import "os"

func try(name string, f func(add func(int))) {
	sum := 0
	defer func() {
		result := "sum " + string(rune('0'+sum))
		if recover() != nil {
			result = "panic"
		}
		os.Stdout.WriteString(name + ": " + result + "\n")
	}()
	f(func(i int) { sum += i })
}

type list struct {
	array *[3]int
	next  *list
}

func main() {
	var p *[3]int
	var l *list
	grid, index := [2][3]int{}, 5
	null := func() *[3]int { return p }

	try("key", func(add func(int)) {
		for i := range *p {
			add(i)
		}
	})
	try("no variable", func(add func(int)) {
		for range *p {
			add(1)
		}
	})
	try("assigned key", func(add func(int)) {
		var i any
		for i = range *p {
			add(i.(int))
		}
	})
	try("field", func(add func(int)) {
		for i := range l.next.array {
			add(i)
		}
	})
	try("index", func(add func(int)) {
		for i := range [3]int(grid[index]) {
			add(i)
		}
	})
	try("function literal", func(add func(int)) {
		for i := range [3]func() *[3]int{1: func() *[3]int { return null() }} {
			add(i)
		}
	})

	// These evaluate the operand.
	try("call", func(add func(int)) {
		for i := range *null() {
			add(i)
		}
	})
	try("two variables", func(add func(int)) {
		for i, v := range *p {
			add(i + v)
		}
	})
	try("blank value", func(add func(int)) {
		for i, _ := range *p {
			add(i)
		}
	})
}
