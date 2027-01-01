// stderr

// A method that keeps its argument takes over the reference of the caller if that needs fewer
// counts. A call through an interface does not know that.
package main

type list struct{ calls []func(int) int }

type adder interface{ add(func(int) int) adder }

func (l *list) add(f func(int) int) adder {
	l.calls = append(l.calls, f)
	return l
}

type number struct{ n int }

func (n *number) plus(i int) int { n.n += i; return n.n }

func start() adder { return &list{} }

func main() {
	n := &number{1}
	a := start().add(n.plus).add(func(i int) int { return i * n.n })
	a.add(n.plus)
	for _, f := range a.(*list).calls {
		println(f(3))
	}
}
