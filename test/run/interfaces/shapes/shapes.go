// Package shapes has types whose methods another package calls through
// interfaces.
package shapes

type Shape interface {
	Area() int
	Name() string
}

// Square is the value itself in no interface.
type Square struct{ Side int }

func (s Square) Area() int    { return s.Side * s.Side }
func (s Square) Name() string { return "square" }

// Counter has methods of a pointer.
type Counter struct{ n int }

func (c *Counter) Add(n int) int { c.n += n; return c.n }
func (c Counter) Value() int     { return c.n }

type private interface{ hidden() string }

type Private struct{ Text string }

func (p Private) hidden() string { return "shapes " + p.Text }

func Hidden(x any) string {
	if p, ok := x.(private); ok {
		return p.hidden()
	}
	return "no method hidden of shapes"
}

// List is a type of each package that uses it.
type List[T any] struct {
	items []T
}

func (l *List[T]) Push(x T) int { l.items = append(l.items, x); return len(l.items) }
func (l *List[T]) Len() int     { return len(l.items) }

type Lener interface{ Len() int }

// NewList does not have the list in an interface.
func NewList() *List[string] {
	l := new(List[string])
	l.Push("a")
	l.Push("b")
	return l
}

// Fixed has a method of values.
type Fixed[T any] struct{ items [3]T }

func (f Fixed[T]) Len() int { return len(f.items) }

// Bools and Bytes have the only values of these types in an interface.
func Bools() any { return &List[bool]{} }
func Bytes() any { return Fixed[*byte]{} }

// Len knows no type with the method.
func Len(x any) int {
	if l, ok := x.(Lener); ok {
		return l.Len()
	}
	return -1
}
