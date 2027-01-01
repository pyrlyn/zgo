// stderr

// A small address that package unsafe has made of nil is a nil pointer, too.
package main

import "unsafe"

type pair struct {
	first  int
	second [2]string
}

func try(name string, f func()) {
	defer func() { println(name, recover().(error).Error()) }()
	f()
}

// Its own defer recovers.
func second(p *pair) (s string) {
	defer func() {
		if recover() != nil {
			s = "nil"
		}
	}()
	return (*(*[2]string)(unsafe.Add(unsafe.Pointer(p), unsafe.Offsetof(p.second))))[1]
}

//go:noinline
func store(p unsafe.Pointer, value int) { *(*int)(p) = value }

func main() {
	p := &pair{1, [2]string{"a", "b"}}
	println(second(p), second(nil))

	store(unsafe.Pointer(p), 5)
	println(p.first)
	try("store", func() { store(unsafe.Add(nil, 8), 1) })
	try("the last one", func() { store(unsafe.Add(nil, 4088), 1) })
	try("uintptr", func() { println(*(*byte)(unsafe.Pointer(uintptr(unsafe.Pointer((*pair)(nil))) + 1))) })
	try("field", func() { println((*pair)(unsafe.Add(nil, 16)).first) })

	// The same address with another type.
	f := 1.5
	println(*(*uint64)(unsafe.Pointer(&f)))
	var none *float64
	try("no change", func() { println(*(*uint64)(unsafe.Pointer(none))) })
}
