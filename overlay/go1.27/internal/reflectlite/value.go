// Copyright 2009 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

package reflectlite

import (
	"internal/abi"
	"internal/unsafeheader"
	"unsafe"
)

// A Value is a Go value. The zero Value has none.
type Value struct {
	typ *abi.Descriptor
	// The value itself if the type is direct and flagIndir is not set, and otherwise its
	// address.
	ptr unsafe.Pointer
	flag
}

type flag uint8

const (
	flagIndir flag = 1 << iota
	flagAddr       // the address is that of a variable, which Set can change
)

// A ValueError is the value of a panic when a method does not work for a kind.
type ValueError struct {
	Method string
	Kind   Kind
}

func (e *ValueError) Error() string {
	if e.Kind == abi.Invalid {
		return "reflect: call of " + e.Method + " on zero Value"
	}
	return "reflect: call of " + e.Method + " on " + e.Kind.String() + " Value"
}

// ValueOf returns the value in an interface.
func ValueOf(i any) Value {
	e := (*abi.InterfaceMemory)(unsafe.Pointer(&i))
	if e.Type == nil {
		return Value{}
	}
	if e.Type.IsDirectIface() {
		return Value{e.Type, e.Data, 0}
	}
	return Value{e.Type, e.Data, flagIndir}
}

func (v Value) IsValid() bool { return v.typ != nil }
func (v Value) CanSet() bool  { return v.flag&flagAddr != 0 }

func (v Value) Kind() Kind {
	if v.typ == nil {
		return abi.Invalid
	}
	return v.typ.Kind()
}

func (v Value) Type() Type {
	if v.typ == nil {
		panic(&ValueError{"reflectlite.Value.Type", abi.Invalid})
	}
	return rtype{v.typ}
}

// pointer returns the value of a direct type.
func (v Value) pointer() unsafe.Pointer {
	if v.flag&flagIndir != 0 {
		return *(*unsafe.Pointer)(v.ptr)
	}
	return v.ptr
}

func (v Value) IsNil() bool {
	switch v.Kind() {
	case abi.Chan, abi.Func, abi.Map, abi.Pointer, abi.UnsafePointer:
		return v.pointer() == nil
	case abi.Interface, abi.Slice:
		return *(*unsafe.Pointer)(v.ptr) == nil
	}
	panic(&ValueError{"reflectlite.Value.IsNil", v.Kind()})
}

func (v Value) Len() int {
	switch v.Kind() {
	case abi.Array:
		return v.typ.Len()
	case abi.Chan:
		p := v.pointer()
		return len(*(*chan int)(unsafe.Pointer(&p)))
	case abi.Map:
		p := v.pointer()
		return len(*(*map[int]int)(unsafe.Pointer(&p)))
	case abi.Slice:
		return (*unsafeheader.Slice)(v.ptr).Len
	case abi.String:
		return (*unsafeheader.String)(v.ptr).Len
	}
	panic(&ValueError{"reflectlite.Value.Len", v.Kind()})
}

func (v Value) Elem() Value {
	switch v.Kind() {
	case abi.Interface:
		return ValueOf(v.inInterface())
	case abi.Pointer:
		p := v.pointer()
		if p == nil {
			return Value{}
		}
		return Value{v.typ.Elem(), p, flagIndir | flagAddr}
	}
	panic(&ValueError{"reflectlite.Value.Elem", v.Kind()})
}

// inInterface returns the value as an interface without methods.
func (v Value) inInterface() (i any) {
	if v.Kind() == abi.Interface {
		if v.typ.NumMethod() == 0 {
			return *(*any)(v.ptr)
		}
		return *(*interface{ M() })(v.ptr)
	}
	e := (*abi.InterfaceMemory)(unsafe.Pointer(&i))
	switch {
	case v.typ.IsDirectIface():
		e.Data = v.pointer()
	case v.flag&flagAddr != 0:
		e.Data = newValue(v.typ)
		assign(v.typ, e.Data, v.ptr)
	default:
		e.Data = v.ptr
	}
	e.Type = v.typ
	return i
}

// Set gives the variable v the value of x.
func (v Value) Set(x Value) {
	if v.typ == nil {
		panic(&ValueError{"internal/reflectlite.Value.Set", abi.Invalid})
	}
	if v.flag&flagAddr == 0 {
		panic("reflect: internal/reflectlite.Value.Set using unaddressable value")
	}
	if x.typ == nil {
		panic(&ValueError{"internal/reflectlite.Value.Set", abi.Invalid})
	}
	switch {
	case directlyAssignable(v.typ, x.typ):
		if x.flag&flagIndir != 0 {
			assign(v.typ, v.ptr, x.ptr)
		} else {
			*(*unsafe.Pointer)(v.ptr) = x.ptr
		}
	case implements(v.typ, x.typ):
		i := x.inInterface()
		if v.typ.NumMethod() == 0 {
			*(*any)(v.ptr) = i
			return
		}
		e := (*abi.InterfaceMemory)(unsafe.Pointer(&i))
		to := (*abi.MethodInterfaceMemory)(v.ptr)
		if e.Type == nil {
			*to = abi.MethodInterfaceMemory{}
		} else {
			*to = abi.MethodInterfaceMemory{Methods: methods(v.typ, e.Type), Data: e.Data}
		}
	default:
		panic("reflectlite.Set: value of type " + x.typ.Str + " is not assignable to type " + v.typ.Str)
	}
}

// newValue returns the address of a new zero value.
//
//go:linkname newValue zgo_new_value
func newValue(t *abi.Descriptor) unsafe.Pointer

// assign copies a value to a variable.
//
//go:linkname assign zgo_assign
func assign(t *abi.Descriptor, to, from unsafe.Pointer)

// methods returns those of t for an interface type that it implements.
//
//go:linkname methods zgo_methods
func methods(i, t *abi.Descriptor) *abi.MethodTable
