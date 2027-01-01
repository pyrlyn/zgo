// Makes the mistake that its argument names, which `zgo build -rcdebug` has to find.
// The compiler does not count references that a program writes as numbers.
package main

import "unsafe"

//go:linkname argument zgo_argument
func argument(i int, to *string)

type node struct {
	next  *node
	value int
}

//go:noinline
func newNode(value int) *node {
	return &node{value: value}
}

// set changes a pointer behind the back of the compiler.
func set(p **node, to uintptr) {
	*(*uintptr)(unsafe.Pointer(p)) = to
}

var sink int

func freed() uintptr {
	return uintptr(unsafe.Pointer(newNode(1)))
}

func doubleFree() {
	p := newNode(1)
	var q *node
	set(&q, uintptr(unsafe.Pointer(p)))
}

func useAfterFree() {
	var p *node
	set(&p, freed())
	sink = p.value
}

func writeAfterFree() {
	address := freed()
	*(*int)(unsafe.Pointer(address + 8)) = 2
}

func retainAfterFree() {
	var p *node
	set(&p, freed())
	keep = p
}

var keep *node

// The function writes a string there, and nothing checks what the runtime does. It is found
// when the memory is needed again.
func changeAfterFree() {
	argument(0, (*string)(unsafe.Pointer(freed())))
	for i := range 200_000 {
		keep = newNode(i)
	}
}

func outside() {
	p := newNode(1)
	sink = *(*int)(unsafe.Add(unsafe.Pointer(p), 16))
}

// The number of rounds is not known to the compiler. It would unroll the loop otherwise, and each
// round would have its own place.
func leak() {
	var text string
	argument(1, &text)
	for i := range len(text) {
		p := newNode(i)
		p.next = newNode(-i)
		set(&p, 0)
	}
}

func cycle() {
	p := newNode(1)
	p.next = newNode(2)
	p.next.next = p
}

func clean() {
	keep = newNode(1)
	keep.next = newNode(2)
	text := "a"
	for range 10 {
		text += text
	}
	sink = len(text)
}

func main() {
	var mistake string
	argument(1, &mistake)
	switch mistake {
	case "double free":
		doubleFree()
	case "use after free":
		useAfterFree()
	case "write after free":
		writeAfterFree()
	case "retain after free":
		retainAfterFree()
	case "change after free":
		changeAfterFree()
	case "outside":
		outside()
	case "leak":
		leak()
	case "cycle":
		cycle()
	case "leak and cycle":
		leak()
		cycle()
	default:
		clean()
	}
}
