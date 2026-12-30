// stderr
// Calls of interface methods, embedding, conversions, assertions, type
// switches and comparisons.
package main

import "interfaces/shapes"

type (
	Stringer interface{ String() string }
	Number   interface{ Int() int }
	Both     interface {
		Stringer
		Number
	}
)

// Types of every kind of value in an interface.
type (
	Int     int
	Byte    byte
	Bool    bool
	Float   float64
	Complex complex128
	Text    string
	Empty   struct{}
	Pair    struct {
		name string
		n    int
	}
	One   struct{ p *int }
	Deep  struct{ inner [1]One }
	Large struct{ items [40]int }
	Func  func() int
	Map   map[string]int
	Chan  chan int
	Slice []int
	Point struct{ x, y int }
)

func (x Int) String() string    { return "Int" }
func (x Int) Int() int          { return int(x) }
func (x Byte) Int() int         { return int(x) }
func (x Bool) Int() int         { return map1(bool(x)) }
func (x Float) Int() int        { return int(x * 2) }
func (x Complex) Int() int      { return int(real(x)) + int(imag(x)) }
func (x Text) String() string   { return string(x) + "!" }
func (x Text) Int() int         { return len(x) }
func (Empty) Int() int          { return 7 }
func (x Pair) String() string   { return x.name }
func (x Pair) Int() int         { return x.n }
func (x One) Int() int          { return *x.p }
func (x Deep) Int() int         { return *x.inner[0].p + 1 }
func (x Large) Int() int        { return x.items[39] }
func (f Func) Int() int         { return f() }
func (m Map) Int() int          { return map1(m == nil) }
func (c Chan) Int() int         { return map1(c == nil) }
func (s Slice) Int() int        { return len(s) }
func (p *Point) Int() int       { p.x++; return p.x + p.y }
func (p *Point) Large() [40]int { return [40]int{39: p.y} }
func (p *Point) Many(a, b, c, d, e, f, g, h, i int, s string) (string, int, error) {
	return s, a + b + c + d + e + f + g + h + i + p.x, nil
}

func map1(b bool) int {
	if b {
		return 1
	}
	return 0
}

func dispatch() {
	n := 41
	p := &Point{1, 2}
	for _, x := range []Number{
		Int(1), Byte(200), Bool(true), Float(1.5), Complex(1 + 2i), Text("four"), Empty{}, Pair{"p", 8},
		One{&n}, Deep{[1]One{{&n}}}, Large{[40]int{39: 9}}, Func(func() int { return n }), Map(nil), Chan(nil),
		Slice{1, 2, 3}, p, p,
	} {
		println(x.Int())
	}
	many := interface {
		Large() [40]int
		Many(a, b, c, d, e, f, g, h, i int, s string) (string, int, error)
	}(p)
	s, sum, err := many.Many(1, 2, 3, 4, 5, 6, 7, 8, 9, "many")
	println(s, sum, err == nil, many.Large()[39])
}

// An interface holds a copy.
func copies() {
	pair := Pair{"before", 1}
	var x any = pair
	pair.name = "after"
	y := x
	println(x.(Pair).name, y.(Pair).name, pair.name)
	array := [3]int{1, 2, 3}
	x = array
	array[0] = 10
	println(x.([3]int)[0], array[0])
}

// Embedding

type (
	Named struct {
		shapes.Square
		Label string
	}
	Pointed struct {
		*shapes.Counter
	}
	Wrapped struct {
		shapes.Shape
		scale int
	}
	Outer struct {
		Wrapped
		extra int
	}
	// The word of an interface is the pointer in it.
	Twice struct {
		*Point
	}
	hidden struct {
		shapes.Private
		n int
	}
)

func (n Named) Name() string { return n.Label }
func (w Wrapped) Area() int  { return w.scale * w.Shape.Area() }

type adder interface {
	Add(int) int
	Value() int
}

func (hidden) hidden() string { return "main" }

func embedding() {
	for _, s := range []shapes.Shape{
		shapes.Square{3}, &shapes.Square{4}, Named{shapes.Square{5}, "named"}, &Named{shapes.Square{6}, "pointer"},
		Wrapped{shapes.Square{2}, 10}, &Wrapped{Named{shapes.Square{1}, "inner"}, 3}, Outer{Wrapped{shapes.Square{7}, 2}, 0},
		struct{ shapes.Shape }{shapes.Square{8}},
		struct {
			n int
			*Named
		}{1, &Named{shapes.Square{9}, "unnamed"}},
	} {
		println(s.Name(), s.Area())
	}
	c := &shapes.Counter{}
	for _, a := range []adder{c, Pointed{c}, &Pointed{c}, struct{ *shapes.Counter }{c}} {
		println(a.Add(1), a.Value())
	}
	var n Number = Twice{&Point{1, 1}}
	println(n.Int(), n.Int())

	// Both packages have a method with this name, and they are different ones.
	println(shapes.Hidden(shapes.Private{"private"}), shapes.Hidden(hidden{shapes.Private{"embedded"}, 1}), shapes.Hidden(1))
	var x any = hidden{shapes.Private{"embedded"}, 1}
	println(x.(interface{ hidden() string }).hidden())
	x = shapes.Private{}
	_, ok := x.(interface{ hidden() string })
	println(ok)
}

// Conversions between interfaces, assertions and type switches

func describe(x any) string {
	switch x := x.(type) {
	case nil:
		return "nil"
	case int:
		return "int"
	case Both:
		return "both " + x.String()
	case Stringer:
		return "stringer " + x.String()
	case interface{ Int() int }:
		if x.Int() > 100 {
			return "large number"
		}
		return "number"
	case error:
		return "error " + x.Error()
	case []int, [2]string:
		return "list"
	case func():
		return "function"
	case *int:
		return "pointer"
	}
	return "other"
}

type failure string

func (f failure) Error() string { return string(f) }

type label struct{ a, b string }

func (l *label) String() string { return l.a + l.b }

func conversions() {
	for _, x := range []any{
		nil, 1, Int(1), Text("text"), &label{"la", "bel"}, label{}, Byte(3), Byte(130), failure("failed"),
		[]int{1}, [2]string{}, [3]string{}, func() {}, new(int), new(string), "s", Pair{"pair", 1},
	} {
		println(describe(x))
	}
	var both Both = Pair{"both", 2}
	var s Stringer = both
	var n Number = both
	var x any = both
	println(s.String(), n.Int(), x.(Both).String(), n.(Stringer).String(), s.(Pair).n)
	both = nil
	s, n, x = both, both, both
	println(s == nil, n == nil, x == nil)
	_, ok := n.(Stringer)
	println(ok)
	n = Byte(1)
	t, ok := n.(Stringer)
	println(t == nil, ok)
	b, ok := n.(Byte)
	println(b, ok)
	i, ok := n.(Int)
	println(i, ok)
	// The same methods, but another type.
	var same interface{ Int() int } = n
	println(same == n, same.(Number).Int())
}

// Comparisons

func comparisons() {
	n := 1
	values := []any{
		nil, 1, 2, int8(1), Int(1), 1.0, "a", "b", Text("a"), true, Pair{"a", 1}, Pair{"a", 2}, One{&n}, One{&n}, One{new(int)},
		[2]any{1, "x"}, [2]any{1, "x"}, [2]any{1, "y"}, struct{}{}, Empty{}, 1i, &n, &n, (*int)(nil),
	}
	for _, a := range values {
		line := ""
		for _, b := range values {
			if a == b {
				line += "1"
			} else {
				line += "."
			}
		}
		println(line)
	}
	var x, y Number = Int(3), Pair{"", 3}
	println(x == y, x == Number(Int(3)), x == Int(3), y != Pair{"", 3}, any(x) == any(Int(3)))
	var e error = failure("a")
	println(e == failure("a"), e == failure("b"), e == nil)
	// Slices cannot be compared, but nothing compares them here.
	println(any([]int{}) == any(1), any([]int{}) == nil)
}

// Method values and expressions

func values() {
	var n Number = Int(5)
	f := n.Int
	n = Int(6)
	g := Number.Int
	println(f(), n.Int(), g(n), g(Byte(9)))
	var s shapes.Shape = Named{shapes.Square{3}, "value"}
	name, area := s.Name, shapes.Shape.Area
	println(name(), area(s))
}

// Other packages know the method Len, and one has the list without its methods.
func lists() {
	l := shapes.NewList()
	println(shapes.Len(l), shapes.Len(*l), shapes.Len(&shapes.List[int]{}))
	x := shapes.Bools()
	_, ok := x.(*shapes.List[bool])
	println(ok, shapes.Len(x))
	bytes := []shapes.Fixed[*byte]{{}, {}}
	bytes = append(bytes, bytes...)
	println(bytes[3].Len(), shapes.Len(shapes.Bytes()))
	x = l
	_, ok = x.(*shapes.List[int])
	println(x.(shapes.Lener).Len(), ok, x.(*shapes.List[string]).Push("c"))
}

var (
	global     Both = Pair{"global", 1}
	atStart         = global.String() + describe(global)
	constant   any  = 12
	converted       = Number(global)
	fromStart       = converted.Int()
	assertions      = constant.(int) + 1
)

func main() {
	dispatch()
	copies()
	embedding()
	conversions()
	comparisons()
	values()
	lists()
	println(atStart, constant.(int), converted.Int(), fromStart, assertions)
}
