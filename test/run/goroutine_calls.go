// stderr

// Everything that a `go` can call. There is nothing yet that goroutines can wait
// for, so they look at variables again and again. That works as long as the loop
// lets others run.
package main

const count = 200

type node struct {
	next *node
	name string
}

type counter struct {
	last *node
	sums [3]int
}

type adder interface{ add(kind, i int, n *node) }

var (
	done    [9][count]bool
	results [9][count]int
)

//go:noinline
func named(i int, n *node, rest ...string) {
	length := 0
	for ; n != nil; n = n.next {
		length += len(n.name)
	}
	for _, s := range rest {
		length += len(s)
	}
	finish(0, i, length)
}

func (c *counter) add(kind, i int, n *node) { finish(kind, i, c.sums[2]+len(c.last.name)+len(n.name)) }
func (c counter) value(i int)               { finish(2, i, c.sums[1]+len(c.last.name)) }

func generic[T any](i int, list []T) { finish(3, i, len(list)) }

func finish(kind, i, result int) {
	results[kind][i] = result + i
	done[kind][i] = true
}

func allDone() bool {
	for kind := range done {
		for _, d := range done[kind] {
			if !d {
				return false
			}
		}
	}
	return true
}

func start(i int) {
	list := &node{&node{nil, "first"}, "second"}
	go named(i, list, "a", "bc")
	c := counter{list, [3]int{1, 20, 300}}
	go c.add(1, i, list.next)
	go c.value(i)
	go generic(i, []*node{list, list.next})
	go func() {
		// The variables are still those of the call that is over.
		c.sums[0]++
		finish(4, i, c.sums[0]+len(list.next.name))
	}()
	var a adder = &c
	go a.add(8, i, list)
	method := c.value
	c.sums[1] = 0
	go func(f func(int)) {
		go func() {
			f(i)
			finish(5, i, 1)
		}()
		finish(6, i, 2)
	}(method)
	defer func() { go finish(7, i, 3) }()
}

func main() {
	for i := range count {
		start(i)
	}
	for !allDone() {
	}
	for kind := range results {
		sum := 0
		for _, r := range results[kind] {
			sum += r
		}
		println(kind, sum)
	}
}
