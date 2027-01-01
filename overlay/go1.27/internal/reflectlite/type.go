// Copyright 2009 The Go Authors. All rights reserved.
// Use of this source code is governed by a BSD-style
// license that can be found in the LICENSE file.

// Package reflectlite is the small part of package reflect that other packages of the
// standard library can use, as reflect imports them. Like there, the documentation of
// reflect says what all of this does.
package reflectlite

import "internal/abi"

// A Type is a Go type.
type Type interface {
	Name() string
	PkgPath() string
	Size() uintptr
	Kind() Kind
	Implements(u Type) bool
	AssignableTo(u Type) bool
	Comparable() bool
	String() string
	Elem() Type

	common() *abi.Descriptor
}

type Kind = abi.Kind

const Ptr = abi.Pointer

const (
	Interface = abi.Interface
	Slice     = abi.Slice
	String    = abi.String
	Struct    = abi.Struct
)

type rtype struct {
	t *abi.Descriptor
}

func toType(t *abi.Descriptor) Type {
	if t == nil {
		return nil
	}
	return rtype{t}
}

// TypeOf returns the type of the value in an interface, or nil.
func TypeOf(i any) Type { return toType(abi.DescriptorOf(i)) }

func (t rtype) common() *abi.Descriptor { return t.t }
func (t rtype) String() string          { return t.t.Str }
func (t rtype) PkgPath() string         { return t.t.Path }
func (t rtype) Size() uintptr           { return t.t.Size() }
func (t rtype) Kind() Kind              { return t.t.Kind() }
func (t rtype) Comparable() bool        { return t.t.IsComparable() }

func (t rtype) Name() string {
	if !t.t.HasName() {
		return ""
	}
	s := t.String()
	i := len(s) - 1
	for depth := 0; i >= 0 && (s[i] != '.' || depth != 0); i-- {
		switch s[i] {
		case ']':
			depth++
		case '[':
			depth--
		}
	}
	return s[i+1:]
}

func (t rtype) Elem() Type {
	if t.t.Elem() == nil {
		panic("reflect: Elem of invalid type " + t.String())
	}
	return rtype{t.t.Elem()}
}

func (t rtype) Implements(u Type) bool {
	if u == nil {
		panic("reflect: nil type passed to Type.Implements")
	}
	if u.Kind() != Interface {
		panic("reflect: non-interface type passed to Type.Implements")
	}
	return implements(u.common(), t.t)
}

func (t rtype) AssignableTo(u Type) bool {
	if u == nil {
		panic("reflect: nil type passed to Type.AssignableTo")
	}
	return directlyAssignable(u.common(), t.t) || implements(u.common(), t.t)
}

// implements reports whether v has all methods of the interface type t. Both lists have
// the same order.
func implements(t, v *abi.Descriptor) bool {
	if t.Kind() != Interface {
		return false
	}
	wanted := t.Methods.Slice()
	for _, m := range v.Methods.Slice() {
		if len(wanted) == 0 {
			break
		}
		if m.MemberName == wanted[0].MemberName && m.Type == wanted[0].Type {
			wanted = wanted[1:]
		}
	}
	return len(wanted) == 0
}

// directlyAssignable reports whether a variable of type t can have the memory of a value
// of type v.
func directlyAssignable(t, v *abi.Descriptor) bool {
	if t == v {
		return true
	}
	if t.HasName() && v.HasName() || t.Kind() != v.Kind() {
		return false
	}
	return haveIdenticalUnderlyingType(t, v)
}

func haveIdenticalUnderlyingType(t, v *abi.Descriptor) bool {
	if t == v {
		return true
	}
	kind := t.Kind()
	if kind != v.Kind() {
		return false
	}
	switch kind {
	case abi.Array:
		return t.Len() == v.Len() && t.Elem() == v.Elem()
	case abi.Chan:
		return t.Elem() == v.Elem() && (v.ChanDir() == abi.BothDir || v.ChanDir() == t.ChanDir())
	case abi.Func:
		return t.IsVariadic() == v.IsVariadic() && same(t.Params(), v.Params()) && same(t.Results(), v.Results())
	case abi.Interface:
		// Those with methods need another method table.
		return t.NumMethod() == 0 && v.NumMethod() == 0
	case abi.Map:
		return t.Key() == v.Key() && t.Elem() == v.Elem()
	case abi.Pointer, abi.Slice:
		return t.Elem() == v.Elem()
	case abi.Struct:
		return same(t.Fields(), v.Fields())
	}
	return true
}

func same[T comparable](a, b []T) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
