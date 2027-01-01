// stderr

// Every way that a program can hold, move and drop a reference. No object may
// be left at the end, and none may be freed before its last use: what `spoil`
// allocates would show in its place.
package main

import "unsafe"

type node struct {
	name string
	next *node
	list []*node
}

type shape interface{ area() int }
type square struct{ side *int }
type large struct {
	head [30]int
	last *node
	any  shape
}

func (s square) area() int  { return *s.side * *s.side }
func (n *node) area() int   { return len(n.name) }
func (l large) tail() *node { return l.last }

var trash []*node

// spoil takes the memory of objects that have been freed.
func spoil() {
	for i := 0; i < 20; i++ {
		trash = append(trash, &node{name: "spoiled"})
	}
	trash = nil
}

func made(name string) *node { return &node{name: name + "!"} }
func number(n int) *int      { return &n }

func two(name string) (*node, string) {
	n := made(name)
	return n, n.name
}

// Parameters, results and variables that get other values.
func variables() {
	a := made("a")
	b := a
	a = made("b")
	a, b = b, a
	spoil()
	println(a.name, b.name)
	a.next = b
	b = nil
	spoil()
	println(a.next.name)
	a = a.next
	spoil()
	println(a.name)
	n, s := two("c")
	n = nil
	spoil()
	println(s, n == nil)
	made("unused")
	_ = made("blank")
}

func early(n *node, i int) string {
	kept := made("kept")
	if i == 0 {
		return n.name
	}
	for {
		next := made("next")
		if i == 1 {
			return next.name
		}
		if i == 2 {
			next = kept
			break
		}
		kept = next
		i--
	}
	spoil()
	return kept.name
}

// A list that grows in a loop, and shrinks from its start.
func loops() {
	var first *node
	for _, name := range []string{"x", "y", "z"} {
		first = &node{name: name + name, next: first}
	}
	spoil()
	for n := first; n != nil; n = n.next {
		first = n.next
		spoil()
		println(n.name)
	}
	var pick *node
	for i := range 5 {
		switch {
		case i == 1:
			continue
		case i%2 == 0:
			pick = made("even")
		default:
			pick = &node{name: "odd", next: pick}
		}
	}
	spoil()
	println(pick.name, pick.next == nil)
}

// Arrays, structs, slices, strings and interfaces.
func aggregates() {
	pair := [2]*node{made("p"), made("q")}
	copied := pair
	pair[0] = nil
	i := len(trash) + 1
	pair[i] = copied[0]
	spoil()
	println(copied[0].name, copied[1].name, pair[1].name)

	l := large{last: made("last"), any: square{number(3)}}
	m := l
	l = large{any: made("node")}
	spoil()
	println(m.last.name, m.tail().name, m.any.area(), l.any.area(), l.last == nil)

	var s shape = square{number(4)}
	if q, ok := s.(square); ok {
		s = nil
		spoil()
		println(*q.side)
	}
	s = made("four")
	switch v := s.(type) {
	case *node:
		s = nil
		spoil()
		println(v.name)
	}

	text := made("text").name
	part := text[1:3]
	text = ""
	spoil()
	println(part, []byte(part)[0], string([]byte(part)), "<"+part+">", part+text)
}

func slices() {
	list := []*node{made("0"), made("1"), made("2")}
	for i := 3; i < 20; i++ {
		list = append(list, list[i-3])
	}
	tail := list[17:]
	list = nil
	spoil()
	println(tail[0].name, tail[1].name, tail[2].name)

	list = append([]*node{made("n")}, tail...)
	copy(list[1:], list) // Overlaps to the right,
	spoil()
	println(list[0].name, list[1].name, list[2].name, list[3].name)
	copy(list, list[1:]) // and to the left.
	list = append(list[:1], list[2:]...)
	spoil()
	println(len(list), list[0].name, list[1].name, list[2].name)
	clear(list[1:])
	spoil()
	println(list[0].name, list[1] == nil, list[2] == nil)

	rows := make([][]string, 2)
	for i := range rows {
		rows[i] = append(rows[i], made("row").name, "constant")
	}
	rows[0], rows[1] = rows[1][:1], rows[0]
	spoil()
	println(len(rows[0]), rows[0][0], rows[1][1])

	inside := &made("inside").name
	spoil()
	println(*inside)
	array := &[3]*node{made("array")}
	element := &array[0]
	array = nil
	spoil()
	println((*element).name)
}

// Values that go to their own place, or change places with others.
func moves() {
	a, b := made("a"), made("b")
	a.next, b.next = b, made("c")
	sameA, sameB := a, b
	a.next = sameA.next
	*b = *sameB
	a.list = []*node{b, nil, a.next.next}
	a.list[0] = sameA.list[0]
	copy(a.list, a.list)
	spoil()
	println(a.next.name, b.next.name, a.list[0].name, a.list[2].name)

	// One of them keeps the other, and the last one itself.
	a.next, b.next = b.next, a.next
	spoil()
	println(a.next.name, b.next.name, b.next == b)
	b.next = nil
	a.name, a.next.name = a.next.name, a.name
	i := len(trash)
	list := a.list
	list[i], list[i+1] = list[i+1], list[i]
	list[i], list[i] = list[i+2], list[i]
	x := list[1]
	list[1] = list[2]
	list[2] = x
	spoil()
	println(a.name, a.next.name, list[0] == nil, list[1].name, list[2].name)

	big := []large{{last: a, any: a}, {any: square{number(5)}}}
	a = nil
	big[0], big[1] = big[1], big[0]
	sameBig := big
	big[1], big[1] = sameBig[1], sameBig[1]
	spoil()
	println(big[0].any.area(), big[1].last.name, big[1].any.area(), big[0].last == nil)
	big[0].any, big[1].any = big[1].any, big[0].any
	spoil()
	println(big[0].any.area(), big[1].any.area())
	globals[0], globals[1] = globals[1], globals[0]
	globals[1], globals[0] = globals[0], globals[1]
}

func closures() {
	n := made("captured")
	get := func() string { return n.name }
	set := func(name string) { n = made(name) }
	set("changed")
	spoil()
	println(get(), n.name)
	area := n.area
	n = nil
	spoil()
	println(area())
	make := func() func() *node {
		inner := made("inner")
		return func() *node { return inner }
	}
	spoil()
	println(make()().name)
	each := func(yield func(*node) bool) {
		for range 3 {
			if !yield(made("yielded")) {
				return
			}
		}
	}
	for n := range each {
		spoil()
		println(n.name)
		if len(trash) == 0 {
			break
		}
	}
}

func deferred() (result *node) {
	for i := range 3 {
		n := made("deferred")
		defer func(m *node) { println(i, n.name, m.name) }(made("argument"))
	}
	defer println(made("printed").name)
	defer func() {
		result = &node{name: "result", next: result}
		spoil()
	}()
	return made("returned")
}

// The object lives as long as the address, not as a number of it.
func addresses() int {
	n := &node{name: "address", list: []*node{nil}}
	p := unsafe.Pointer(n)
	n = nil
	spoil()
	name := (*string)(unsafe.Add(p, unsafe.Offsetof(n.name)))
	p = nil
	spoil()
	return len(*name)
}

var global = made("global")
var globals = twice()

func twice() [2]large {
	return [2]large{{last: global}, {any: global}}
}

func main() {
	variables()
	n := made("n")
	for i := range 4 {
		println(early(n, i))
	}
	loops()
	aggregates()
	slices()
	moves()
	closures()
	r := deferred()
	spoil()
	println(r.name, r.next.name)
	println(addresses())
	old := global
	global = &node{name: "new", next: global, list: []*node{old}}
	globals[0] = globals[1]
	spoil()
	println(old.name, global.next.name, globals[0].any.area(), globals[0].last == nil)
}
