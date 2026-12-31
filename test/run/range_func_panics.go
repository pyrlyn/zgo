// unsupported: zgo has no recover yet

// Iterators that break the rules of range-over-func loops. go/ssa panics with
// strings of its own, and gc with runtime errors (docs/go-ssa-audit.md).
package main

import (
	"os"
	"runtime"
)

func try(name string, f func()) {
	defer func() {
		result := "no panic"
		switch err := recover().(type) {
		case runtime.Error:
			result = "runtime error: " + err.Error()
		case string:
			result = err
		}
		os.Stdout.WriteString(name + ": " + result + "\n")
	}()
	f()
}

func twice(yield func(int) bool) {
	yield(1)
	yield(2)
}

func main() {
	try("goes on after break", func() {
		for range twice {
			break
		}
	})
	var body func(int) bool
	keep := func(yield func(int) bool) { body = yield; twice(yield) }
	try("goes on after the loop", func() {
		for range keep {
		}
		body(3)
	})
	try("in the body", func() {
		for range keep {
			body(3)
		}
	})
	hide := func(yield func(int) bool) {
		defer func() { recover() }()
		body = yield
		yield(1)
	}
	try("hides a panic", func() {
		for range hide {
			panic("of the body")
		}
	})
	try("goes on after a panic", func() { body(2) })
	try("lets a panic through", func() {
		for range twice {
			panic("of the body")
		}
	})
}
