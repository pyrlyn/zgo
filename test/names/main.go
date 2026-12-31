// The names that stock Go gives to functions if it inlines nothing, which
// zgo has to give them too. Each function prints its own.
package main

import (
	"fmt"
	"runtime"

	"names/lib.v1"
)

func show() {
	var callers [1]uintptr
	runtime.Callers(2, callers[:])
	fmt.Println(runtime.FuncForPC(callers[0] - 1).Name())
}

type T struct{ x int }

func (T) Value()    { show() }
func (*T) Pointer() { show() }

type G[K comparable, V any] struct {
	key   K
	value V
}

func (G[K, V]) Value()    { show() }
func (*G[K, V]) Pointer() { show() }

func generic[P any](P) {
	show()
	func() { show() }()
}

func two(yield func(int) bool) {
	show()
	_ = yield(1) && yield(2)
}

func init() { show() }

func init() {
	show()
	func() { show() }()
}

var variable = func() int {
	show()
	func() { show() }()
	return 1
}()

var other = func() int { show(); return 2 }()

func literals() {
	func() {
		show()
		func() { show() }()
		for range two {
			show()
			func() { show() }()
			break
		}
	}()
	func() { show() }()
}

func loops() {
	for range two {
		show()
		for range two {
			show()
			func() {
				show()
				for range two {
					show()
					break
				}
			}()
			break
		}
		for range two {
			show()
			break
		}
		func() { show() }()
		func() { show() }()
		break
	}
	func() { show() }()
	for range two {
		show()
		break
	}
}

func deferred() {
	defer show()
	defer func() { show() }()
	go func() {}()
}

func main() {
	show()
	T{}.Value()
	(&T{}).Pointer()
	G[int, string]{}.Value()
	(&G[string, [2][]int]{}).Pointer()
	generic(1)
	generic([]map[string][2]int{})
	literals()
	loops()
	deferred()
	lib.Function(show)
	_, _ = variable, other
}
