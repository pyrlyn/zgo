// Prints how stock Go lays out the types of the package next to it. A test
// makes that package, and compares the lines with zgo's.
package main

import (
	"fmt"
	"reflect"
	"strings"
	"unsafe"

	"example.com/layout/types"
)

const word = unsafe.Sizeof(uintptr(0))

// The start of internal/abi.Type.
type rtype struct {
	size, pointerBytes uintptr
	hash               uint32
	flags              uint8
	_                  [3]uint8
	equal              func(unsafe.Pointer, unsafe.Pointer) bool
	gcData             *byte
}

const (
	regularMemory  = 1 << 3
	gcMaskOnDemand = 1 << 4
	directIface    = 1 << 5
)

// Marks the words of a value at offset that are references.
func walk(t reflect.Type, offset uintptr, references map[uintptr]bool) {
	switch t.Kind() {
	case reflect.Pointer, reflect.UnsafePointer, reflect.Func, reflect.Chan, reflect.Map, reflect.String, reflect.Slice:
		references[offset/word] = true
	case reflect.Interface:
		references[offset/word+1] = true
	case reflect.Array:
		if t.Elem().Size() == 0 {
			return
		}
		for i := range t.Len() {
			walk(t.Elem(), offset+uintptr(i)*t.Elem().Size(), references)
		}
	case reflect.Struct:
		for i := range t.NumField() {
			walk(t.Field(i).Type, offset+t.Field(i).Offset, references)
		}
	}
}

func bitmap(t reflect.Type) string {
	references := make(map[uintptr]bool)
	walk(t, 0, references)
	r := (*rtype)(reflect.ValueOf(t).UnsafePointer())
	var bits strings.Builder
	for i := range r.pointerBytes / word {
		if references[i] {
			bits.WriteByte('1')
		} else {
			bits.WriteByte('0')
		}
		if r.flags&gcMaskOnDemand == 0 {
			gc := *(*byte)(unsafe.Add(unsafe.Pointer(r.gcData), i/8))>>(i%8)&1 != 0
			if gc != references[i] {
				panic(fmt.Sprintf("%v: the walk and the bitmap of gc differ at word %d", t, i))
			}
		}
		delete(references, i)
	}
	if len(references) > 0 {
		panic(fmt.Sprintf("%v: references behind PtrBytes", t))
	}
	return bits.String()
}

func main() {
	for i, value := range types.All {
		t := reflect.TypeOf(value).Elem()
		fmt.Printf("%d size %d align %d pointers %s", i, t.Size(), t.Align(), bitmap(t))
		r := (*rtype)(reflect.ValueOf(t).UnsafePointer())
		if t.Comparable() {
			fmt.Print(" comparable")
			if r.flags&regularMemory != 0 {
				fmt.Print(" bytes")
			}
		}
		if r.flags&directIface != 0 {
			fmt.Print(" direct")
		}
		if t.Kind() == reflect.Struct {
			fmt.Print(" offsets")
			for i := range t.NumField() {
				fmt.Printf(" %d", t.Field(i).Offset)
			}
		}
		fmt.Printf(" name %v kind %d package %q", t, t.Kind(), t.PkgPath())
		for i := range t.NumMethod() {
			// Those of an interface can have a package.
			fmt.Printf(" method %s %v", t.Method(i).Name, withoutReceiver(t, t.Method(i).Type))
		}
		fmt.Println()
	}
}

func withoutReceiver(t, method reflect.Type) reflect.Type {
	if t.Kind() == reflect.Interface {
		return method
	}
	var in, out []reflect.Type
	for i := 1; i < method.NumIn(); i++ {
		in = append(in, method.In(i))
	}
	for i := range method.NumOut() {
		out = append(out, method.Out(i))
	}
	return reflect.FuncOf(in, out, method.IsVariadic())
}
