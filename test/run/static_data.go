// stderr

// Objects that are static data get references when the program runs, and the
// leak check has to find all of those released.
package main

type node struct {
	next *node
	name string
	any  any
}

func first(a ...any) any { return a[0].(int) + 1 }

var (
	one   = first(1)
	two   = first(one)
	list  = &node{name: "a", next: &node{name: "b"}}
	table = []*node{{name: "c"}, {name: "d"}}
	boxes = [2]any{&node{name: "e"}, 5}
	deep  = struct{ all map[string]*node }{map[string]*node{"f": {name: "f"}}}
)

//go:noinline
func number(i int) int { return i * 3 }

func main() {
	println(one.(int), two.(int))
	list.next.next = &node{name: "new", any: number(5)}
	list.next.any = number(7)
	for i, n := range table {
		n.next = &node{next: n.next, any: [1]int{number(i)}}
		table[i].name += "!"
	}
	boxes[0].(*node).any = &node{name: table[0].name + "?"}
	deep.all["f"].next = &node{name: table[1].name}
	for n := list; n != nil; n = n.next {
		println(n.name)
	}
	println(list.next.next.any.(int), list.next.any.(int), table[1].next.any.([1]int)[0])
	println(boxes[0].(*node).any.(*node).name, deep.all["f"].next.name)
}
