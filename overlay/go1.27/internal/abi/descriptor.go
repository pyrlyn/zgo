package abi

import "unsafe"

// A Descriptor is what zgo knows about a type when the program runs, as in runtime/abi.zig.
// Two types are equal exactly if their descriptors have the same address.
//
// The type Type of this package is that of gc. Package reflect still has it, and does not
// work.
type Descriptor struct {
	size       uintptr
	_          uintptr // how many bytes the bitmap describes before it repeats
	ptrBytes   uintptr // 0 if the type has no references
	_          *byte
	_          uint64 // the hash
	_          uint8  // the alignment
	kind       Kind
	flags      uint8
	_          uintptr
	comparison unsafe.Pointer // nil if values cannot be compared
	_          List[[3]uintptr]
	Str        string // as reflect.Type.String returns it
	Path       string // of the package that declares the type, or empty
	Methods    List[DescribedMethod]
	*Details
}

// A List is a part of a descriptor that has several items.
type List[T any] struct {
	first *T
	len   int
}

func (l List[T]) Slice() []T { return unsafe.Slice(l.first, l.len) }

// A MemberName is the name of a method or field.
type MemberName struct {
	Text string
	Path string // of its package, or empty if the name is exported
}

// IsExported reports whether all packages can use the name.
func (n MemberName) IsExported() bool { return n.Path == "" }

// A DescribedMethod is one of those that a type has, in the order of the names.
type DescribedMethod struct {
	MemberName
	Type *Descriptor    // without the receiver
	Code unsafe.Pointer // nil in an interface type
}

// Details are what only reflection needs.
type Details struct {
	elem     *Descriptor
	key      *Descriptor
	_        *Descriptor
	len      int
	dir      uint8
	variadic bool
	named    bool
	fields   List[DescribedField]
	params   List[*Descriptor]
	results  List[*Descriptor]
}

// A DescribedField is one of a struct.
type DescribedField struct {
	MemberName
	Type     *Descriptor
	Offset   uintptr
	Tag      string
	Embedded bool
}

func (t *Descriptor) Kind() Kind     { return t.kind }
func (t *Descriptor) Size() uintptr  { return t.size }
func (t *Descriptor) Pointers() bool { return t.ptrBytes != 0 }

// HasName reports whether the type is declared, or a predeclared one.
func (t *Descriptor) HasName() bool { return t.named }

// IsDirectIface reports whether an interface has the value itself, which is a reference,
// and not the address of one.
func (t *Descriptor) IsDirectIface() bool { return t.flags&1 != 0 }

// IsComparable reports whether == works. With an interface in the type, it can still panic.
func (t *Descriptor) IsComparable() bool { return t.comparison != nil }

// Elem is that of an array, channel, map, pointer or slice, and nil for other types.
func (t *Descriptor) Elem() *Descriptor { return t.elem }

// Key is that of a map, and nil for other types.
func (t *Descriptor) Key() *Descriptor { return t.key }

// Len is that of an array, and 0 for other types.
func (t *Descriptor) Len() int { return t.len }

// ChanDir is that of a channel, and InvalidDir for other types.
func (t *Descriptor) ChanDir() ChanDir { return ChanDir(t.dir) }

// IsVariadic reports whether the last parameter of a function is like ...T.
func (t *Descriptor) IsVariadic() bool { return t.variadic }

// Fields are those of a struct, and Params and Results those of a function.
func (t *Descriptor) Fields() []DescribedField { return t.fields.Slice() }
func (t *Descriptor) Params() []*Descriptor    { return t.params.Slice() }
func (t *Descriptor) Results() []*Descriptor   { return t.results.Slice() }

// NumMethod returns the number of all methods of an interface type, and of the exported
// ones of another type.
func (t *Descriptor) NumMethod() int {
	if t.Kind() == Interface {
		return t.Methods.len
	}
	n := 0
	for _, m := range t.Methods.Slice() {
		if m.IsExported() {
			n++
		}
	}
	return n
}

// An InterfaceMemory is the memory of an interface without methods.
type InterfaceMemory struct {
	Type *Descriptor
	Data unsafe.Pointer
}

// A MethodTable has the methods of a type for an interface. Their code follows.
type MethodTable struct {
	Interface *Descriptor
	Type      *Descriptor
}

// A MethodInterfaceMemory is the memory of an interface with methods.
type MethodInterfaceMemory struct {
	Methods *MethodTable
	Data    unsafe.Pointer
}

// DescriptorOf returns that of the value in an interface, or nil.
func DescriptorOf(a any) *Descriptor {
	return (*InterfaceMemory)(unsafe.Pointer(&a)).Type
}
