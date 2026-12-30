// Package cases has functions that panic for some arguments.
package cases

import "unsafe"

type Point struct{ X, Y int32 }

type Shape interface{ Area() float64 }

// Large is so long that its end is far away from null.
type Large struct {
	Pad  [1 << 40]byte
	Last int64
}

// Small has gaps, and a last field without a size.
type Small struct {
	A    int8
	P    *int64
	B    bool
	F    float32
	Half [3]Point
	Z    struct{}
}

type One struct {
	_ [0]int64
	P *int64
}

type Number int

type Square struct{ Side int64 }

func (s *Square) Area() float64 { return float64(s.Side * s.Side) }

type Circle struct{ Radius int64 }

func (c *Circle) Area() float64 { return float64(c.Radius*c.Radius) * 3 }

// Input has values of every kind of type. main.go and main.zig make the same
// one.
type Input struct {
	Ints    []int64
	Smalls  []Small
	Empties []struct{}
	Nothing []int16
	Text    string
	Array   *[5]int16
	Small   *Small
	NoArray *[5]int16
	NoLarge *Large
	NoInt   *int64
	Anys    [9]any
	Shape   Shape
	NoShape Shape
	Bytes   [7]uint8
}

func bit(b bool) int64 {
	if b {
		return 1
	}
	return 0
}

func sum(s []int64) (n int64) {
	for _, x := range s {
		n = n*10 + x
	}
	return n*100 + int64(len(s))*10 + int64(cap(s))
}

func text(s string) (n int64) {
	for i := 0; i < len(s); i++ {
		n = n*7 + int64(s[i])
	}
	return n*10 + int64(len(s))
}

// Index uses i as an index of every kind of type.
func Index(in *Input, n, i int64) int64 {
	switch n {
	case 0:
		return in.Ints[i]
	case 1:
		return in.Ints[uint64(i)]
	case 2:
		return in.Ints[int8(i)]
	case 3:
		return in.Ints[uint8(i)]
	case 4:
		s := &in.Smalls[i]
		return int64(s.A) + int64(s.Half[2].Y) + int64(s.F*2) + bit(s.B)
	case 5:
		return int64(in.Smalls[i].Half[i].X)
	case 6:
		in.Empties[i] = struct{}{}
		return 1
	case 7:
		return int64(in.Nothing[i])
	case 8:
		return int64(in.Text[i])
	case 9:
		return int64(in.Text[uint32(i)])
	case 10:
		return int64(in.Array[i])
	case 11:
		return int64(in.NoArray[i])
	case 12:
		a := *in.Array
		return int64(a[i])
	case 13:
		return int64(pick(*in.Array, i))
	case 14:
		var local [9]int64
		for j := range local {
			local[j] = int64(j) * i
		}
		local[i]++
		return local[i] + local[8]
	case 15:
		return in.Ints[3]
	case 16:
		return in.Ints[4]
	case 17:
		return int64(in.Bytes[i&7])
	case 18:
		return int64((*in).Bytes[6])
	case 19:
		// Go 1.27.1 says 0 for constants above 31 on arm64.
		return in.Ints[31]
	case 20:
		return int64(in.Nothing[0])
	}
	in.Ints[0], in.Ints[i] = in.Ints[i], in.Ints[0]
	return sum(in.Ints)
}

func pick(a [5]int16, i int64) int16 { return a[i] }

// Slice uses i, j and k as the bounds of a slice.
func Slice(in *Input, n, i, j, k int64) int64 {
	switch n {
	case 0:
		return sum(in.Ints[i:j:k])
	case 1:
		return sum(in.Ints[:j:k])
	case 2:
		return sum(in.Ints[i:j])
	case 3:
		return sum(in.Ints[i:]) + k
	case 4:
		return sum(in.Ints[:j]) + k
	case 5:
		return sum(in.Ints[uint8(i):uint16(j):uint64(k)])
	case 6:
		s := in.Array[i:j:k]
		return int64(len(s)*10 + cap(s))
	case 7:
		s := in.Array[i:j]
		if len(s) > 0 {
			return int64(s[0])
		}
		return int64(cap(s)) - 100
	case 8:
		return text(in.Text[i:j]) + k
	case 9:
		return text(in.Text[i:]) - text(in.Text[:j])
	case 10:
		s := in.Smalls[i:j]
		if len(s) > 1 {
			return int64(s[1].A)
		}
		return int64(cap(s))
	case 11:
		return int64(len(in.NoArray[i:j]))
	case 12:
		return int64(len(in.Nothing[i:j]))
	case 13:
		return int64(len(in.Empties[i:j:k]))
	case 14:
		return sum(in.Ints[1:3:4]) + text(in.Text[2:4])
	case 15:
		s := in.Array[2:4:5]
		return int64(s[1])
	}
	return sum(in.Ints[i:][:j]) + k
}

// Pointer uses pointers, some of which are nil.
func Pointer(in *Input, n, i int64) int64 {
	switch n {
	case 0:
		return in.NoLarge.Last
	case 1:
		in.NoLarge.Last = i
	case 2:
		return int64(in.NoLarge.Pad[i])
	case 3:
		return *in.NoInt
	case 4:
		*in.NoInt = i
	case 5:
		p := in.Small.P
		*p += i
		return *p
	case 6:
		s := *in.Small
		s.Half[1].X = int32(i)
		return int64(s.Half[1].X) + int64(in.Small.Half[1].X) + *s.P + bit(s.B)
	case 7:
		*in.Small = Small{A: int8(i), P: in.Small.P, B: i > 2, F: float32(i) / 4}
		s := in.Small
		return int64(s.A) + bit(s.B)*1000 + int64(s.F*4) + int64(s.Half[2].X)
	case 8:
		last := (*Small)(nil)
		for j := range i {
			var s Small
			if s.P == nil && last == nil {
				s.P = in.Small.P
			}
			n += *s.P + j
		}
		return n
	case 9:
		return bit(in.NoInt == nil) + 2*bit(in.Small.P != nil) + 4*bit(in.NoInt == in.Small.P)
	case 10:
		_ = *in.NoArray
	case 11:
		return int64((*[2]int64)(in.Ints[:i])[1])
	case 12:
		return int64(len((*[0]int64)(in.Ints[i:])))
	case 13:
		a := [3]int64(in.Ints[i:])
		return a[2]
	case 14:
		return bit((*[0]int16)(in.Nothing) == nil) + 2*bit((*[0]int64)(in.Ints[:0]) == nil)
	case 16:
		p := unsafe.Pointer(in.NoInt)
		return bit(p == nil) + 2*bit(unsafe.Pointer(in.Small) != nil) + *(*int64)(unsafe.Pointer(in.Small.P))
	case 15:
		return int64((*[3]int64)(in.Ints[i : i+3])[i])
	}
	return 0
}

// Assert finds out what an interface holds.
func Assert(in *Input, n, i int64) int64 {
	x := in.Anys[i]
	switch n {
	case 0:
		return int64(x.(int))
	case 1:
		return int64(x.(Point).Y)
	case 2:
		return *x.(*int64)
	case 3:
		return *x.(One).P
	case 4:
		return int64(x.(Number))
	case 5:
		return text(x.(string))
	case 6:
		_ = x.(any)
	case 7:
		return in.NoShape.(*Circle).Radius
	case 8:
		_ = in.NoShape.(any)
	case 9:
		return int64(x.([3]int32)[2])
	case 10:
		return int64(len(x.([]int64)))
	case 11:
		switch x := x.(type) {
		case nil:
			return 1
		case int:
			return int64(x)
		case Number:
			return int64(x) * 2
		case Point:
			return int64(x.X)
		case One:
			return *x.P + 1
		case string:
			return text(x)
		case []int64:
			return sum(x)
		case any:
			return 3
		}
	case 12:
		p, ok := x.(*int64)
		return bit(p != nil) + 2*bit(ok)
	case 13:
		o, ok := x.(One)
		return bit(o.P != nil) + 2*bit(ok)
	case 14:
		_, ok := in.NoShape.(any)
		return bit(ok)
	case 15:
		type Point struct{ X, Y int32 }
		return int64(x.(Point).X)
	case 16:
		return in.Shape.(*Square).Side
	case 17:
		return in.Shape.(*Circle).Radius
	case 18:
		s, ok := in.Shape.(*Square)
		c, no := in.Shape.(*Circle)
		return s.Side + bit(ok)*100 + bit(c != nil)*10 + bit(no)*1000
	case 19:
		_, ok := in.Shape.(any).(*Square)
		return bit(ok)
	}
	return 0
}

func (p Point) Sum(n int64) int64 { return int64(p.X)*10 + int64(p.Y) + n }

func (p *Point) Move(n int64) int64 {
	p.X += int32(n)
	return int64(p.X)
}

type Holder struct {
	*Point
	f func(int64) int64
}

type pairOf[T any] struct{ a, b T }

func (p pairOf[T]) First(n int64) T { return p.a }

func seq(yield func(int64) bool) {
	for i := int64(0); i < 5 && yield(i); i++ {
	}
}

// Range has loops over iterators that call the body once more than they may.
func Range(in *Input, n, i int64) (r int64) {
	var body func(int64) bool
	keep := func(yield func(int64) bool) {
		body = yield
		seq(yield)
	}
	defiant := func(yield func(int64) bool) {
		seq(yield)
		if i != 0 {
			yield(100)
		}
	}
	switch n {
	case 0:
		for x := range defiant {
			r += x
			if x == 2 {
				break
			}
		}
	case 1:
		for x := range defiant {
			r += x
		}
	case 2:
		for x := range keep {
			r += x
		}
		if i != 0 {
			body(1)
		}
	case 3:
		for x := range keep {
			if r += x; x == 3 {
				break
			}
		}
		if i != 0 {
			body(1)
		}
	case 4:
		for x := range keep {
			r += x
			if i != 0 {
				body(x)
			}
		}
	case 5:
	outer:
		for x := range defiant {
			for y := range defiant {
				if r += x * y; x == 3 {
					break outer
				}
			}
		}
	case 6:
		for x := range defiant {
			for y := range seq {
				if r += x * y; x == 3 {
					return r
				}
			}
		}
	case 7:
		var none func(func(int64) bool)
		if i == 0 {
			none = seq
		}
		for x := range none {
			r += x
		}
	case 8:
		for x := range defiant {
			r += in.Ints[x&3+i]
		}
	}
	return r
}

// Call calls function values. Three pointers in it are nil if i is not 0.
func Call(in *Input, n, i int64) int64 {
	point := &Point{X: 1, Y: 2}
	pair := &pairOf[int64]{a: 5}
	holder := &Holder{point, func(n int64) int64 { return in.Ints[n] }}
	var f func(int64) int64
	if i != 0 {
		point, pair, holder.Point = nil, nil, nil
	} else {
		f = point.Sum
	}
	switch n {
	case 0:
		return f(i)
	case 1:
		// The bound of the slice is found in the closure.
		return holder.f(i * 4)
	case 2:
		return (*Point).Sum(point, 4)
	case 3:
		method := (*Point).Sum
		return method(point, 4)
	case 4:
		return point.Sum(4)
	case 5:
		f = point.Sum
		return f(4)
	case 6:
		// The method gets the nil pointer.
		f = point.Move
		return f(4)
	case 7:
		return Holder.Sum(*holder, 4)
	case 8:
		return (*Holder).Sum(holder, 4)
	case 9:
		return (*Holder).Move(holder, 4)
	case 10:
		return (*pairOf[int64]).First(pair, 4)
	case 11:
		var none *Holder
		if i == 0 {
			none = holder
		}
		return none.f(1)
	}
	return 0
}

type Summer interface{ Sum(n int64) int64 }

// Dynamic calls, converts and compares interfaces.
func Dynamic(in *Input, n, i int64) int64 {
	x, y := in.Anys[i], in.Anys[i]
	switch n {
	case 0:
		return x.(Summer).Sum(1)
	case 1:
		return x.(interface{ Sum(n int64) int64 }).Sum(1)
	case 2:
		_, ok := x.(Summer)
		return bit(ok)
	case 3:
		return bit(x == y)
	case 4:
		return bit(x == in.Anys[(i+1)%9])
	case 5:
		return bit([2]any{1, x} == [2]any{1, y}) + 2*bit([2]any{1, x} == [2]any{2, y})
	case 6:
		type named struct {
			name string
			x    any
		}
		return bit(any(named{"a", x}) == any(named{"a", y})) + 2*bit(any(named{"a", x}) == any(named{"b", y}))
	case 7:
		return int64(in.NoShape.Area())
	case 8:
		// A nil interface has no method value, even if nothing calls it.
		area := in.NoShape.Area
		return bit(area != nil)
	case 9:
		// gc calls the method directly if it knows the type, and then has
		// another text.
		var none *Point
		return []Summer{&Point{X: 1}, none}[i&1].Sum(1)
	case 10:
		return in.Shape.(Summer).Sum(1)
	case 11:
		return in.NoShape.(Summer).Sum(1)
	case 12:
		var s Summer
		s, ok := in.Shape.(Summer)
		return bit(s == nil) + 2*bit(ok)
	case 13:
		return []Summer{Holder{}, &Holder{Point: &Point{X: 1}}}[i&1].Sum(1)
	case 14:
		return []Summer{&Holder{}, Holder{Point: &Point{X: 1}}}[i&1].Sum(1)
	case 15:
		// The method is that of an embedded interface.
		wide, _ := x.(wide)
		return wide.Sum(1)
	case 16:
		wide, _ := x.(wide)
		return callSum(wide)
	case 17:
		sum := bind[wide](nil)
		return bit(sum != nil)
	case 18:
		s, _ := x.(Summer)
		_ = s.(Summer)
		sum := s.Sum
		return sum(1)
	}
	return 0
}

type wide interface {
	Summer
	isWide()
}

func (p Point) isWide() {}

func callSum(w wide) int64 {
	sum := w.Sum
	return sum(1)
}

func bind[S Summer](s S) func(int64) int64 { return s.Sum }

// pointers makes interfaces that need no object.
func pointers(p *Point, m map[string]int, c chan int, f func(), o One, a [1]*Point) [9]any {
	return [9]any{p, m, c, f, o, a, Summer(p), 7, "text"}
}

// Defer has deferred calls that cannot be made if i is 1.
func Defer(in *Input, n, i int64) (r int64) {
	shape, set := Shape(&Square{Side: 6}), func() { r++ }
	if i == 1 {
		shape, set = nil, nil
	}
	switch n {
	case 0:
		// A nil interface panics before the index does.
		defer shape.Area()
		return in.Ints[i*100]
	case 1:
		defer set()
		return 5
	case 2:
		for range 2 {
			defer shape.Area()
			r = in.Ints[i*100]
		}
	case 3:
		for range 2 {
			defer set()
		}
		return 5
	case 4:
		if i < 2 {
			defer shape.Area()
		}
		defer set()
	case 5:
		return bounded(in, shape, set, i)
	}
	return r
}

// bounded needs no object for its deferred calls.
func bounded(in *Input, s Shape, f func(), i int64) int64 {
	defer f()
	defer s.Area()
	defer add(in, i, "first")
	if i > 1 {
		defer add(in, 2*i, "second")
	}
	defer copy(in.Ints, in.Ints[1:])
	return sum(in.Ints)
}

func add(in *Input, n int64, s string) { *in.Small.P += n + int64(len(s)) }
