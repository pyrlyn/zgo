// unsupported: zgo has no interface values yet

// Constants to which go/ssa gives another type than the specification
// (docs/go-ssa-audit.md): a comparison of two nils, and a complex constant that
// becomes a float. It also leaves offsets in generic structs to the backend.
package main

import (
	"os"
	"unsafe"
)

func check(name string, ok bool) {
	if ok {
		name += ": ok\n"
	} else {
		name += ": wrong\n"
	}
	os.Stdout.WriteString(name)
}

func nils[T any]() int {
	count := 0
	switch []T(nil) {
	case nil:
		count++
	}
	switch (func() T)(nil) {
	case nil:
		count++
	}
	switch (*T)(nil) {
	case any(nil):
	case nil:
		count++
	}
	return count
}

func half[T float32 | float64]() T { return T(0.5 + 0i) }

type inner[T any] struct {
	value T
	Deep  int8
}

type outer[T any] struct {
	head int8
	inner[T]
	named inner[T]
}

func offsets[T any](p *outer[T]) (promoted, explicit uintptr) {
	return unsafe.Offsetof(p.Deep), unsafe.Offsetof(p.named.Deep)
}

func main() {
	check("nil", nils[int]() == 3 && nils[string]() == 3)
	check("complex", half[float32]() == 0.5 && half[float64]() == 0.5)
	var s outer[string]
	promoted, explicit := offsets(&s)
	check("offset", promoted == unsafe.Offsetof(s.Deep) && explicit == unsafe.Sizeof(""))
}
