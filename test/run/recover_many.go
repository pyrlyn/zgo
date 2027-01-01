// stderr

// Every panic and its value are gone after `recover`, so many of them need no more memory
// than one.
package main

type node struct {
	next *node
	v    [4]int
}

func f(i int) (r int) {
	n := &node{v: [4]int{i}}
	defer func() {
		if e := recover(); e != nil {
			r = e.(*node).v[0] + n.v[0]
		}
	}()
	panic(&node{next: n, v: [4]int{1}})
}

func main() {
	s := 0
	for i := range 100_000 {
		s += f(i)
	}
	println(s)
}
