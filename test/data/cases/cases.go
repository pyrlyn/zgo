// Package cases works with strings, slices, structs and arrays. Every function
// writes what it finds as text, which stock Go and zgo have to agree on.
package cases

import "unsafe"

// Text has room for the result of a function.
type Text [8192]byte

func (out *Text) set(text []byte) int64 {
	return int64(copy(out[:], text))
}

func number(text []byte, x int64) []byte {
	var digits [20]byte
	i := len(digits)
	u := uint64(x)
	if x < 0 {
		u = -u
	}
	for u > 0 || i == len(digits) {
		i--
		digits[i] = byte('0' + u%10)
		u /= 10
	}
	if x < 0 {
		text = append(text, '-')
	}
	text = append(text, digits[i:]...)
	return append(text, ' ')
}

func boolean(text []byte, x bool) []byte {
	if x {
		return append(text, "true "...)
	}
	return append(text, "false "...)
}

// Every byte as a number, since a text can have wrong characters.
func bytes(text []byte, s string) []byte {
	text = number(text, int64(len(s)))
	text = append(text, '[')
	for i := 0; i < len(s); i++ {
		text = number(text, int64(s[i]))
	}
	return append(text, "] "...)
}

func ints(text []byte, s []int64) []byte {
	text = number(text, int64(len(s)))
	text = append(text, '[')
	for _, x := range s {
		text = number(text, x)
	}
	return append(text, "] "...)
}

type small struct {
	a int8
	p *int64
	b bool
}

type large struct {
	a [100]int64
	s string
}

type three [3]byte

type node struct {
	name string
	next *node
	left [2]int32
}

// The capacity after every growth. The elements have to be on the heap, as
// stock Go uses other capacities on the stack.
func grow[T any](s *[]T, count, more int64) (sum int64) {
	var zero T
	for i := range count {
		*s = append(*s, zero)
		sum = sum*31 + int64(cap(*s))*(i+1)
	}
	*s = append(*s, make([]T, more)...)
	return sum
}

func capacity[T any](count, more int64) []byte {
	s := new([]T)
	sum := grow(s, count, more)
	text := number(nil, sum)
	text = number(text, int64(len(*s)))
	return number(text, int64(cap(*s)))
}

// Capacity appends `count` single elements and then `more` at once.
func Capacity(out *Text, kind, count, more int64) int64 {
	switch kind {
	case 0:
		return out.set(capacity[byte](count, more))
	case 1:
		return out.set(capacity[int16](count, more))
	case 2:
		return out.set(capacity[float32](count, more))
	case 3:
		return out.set(capacity[int64](count, more))
	case 4:
		return out.set(capacity[*int64](count, more))
	case 5:
		return out.set(capacity[string](count, more))
	case 6:
		return out.set(capacity[complex128](count, more))
	case 7:
		return out.set(capacity[small](count, more))
	case 8:
		return out.set(capacity[three](count, more))
	case 9:
		return out.set(capacity[large](count, more))
	case 10:
		return out.set(capacity[struct{}](count, more))
	case 11:
		return out.set(capacity[[]int32](count, more))
	}
	return 0
}

type list []int64

// Slices changes slices of 0 to 7.
func Slices(out *Text, n, i, j int64) int64 {
	var text []byte
	s := make([]int64, 8, 10)
	for i := range s {
		s[i] = int64(i)
	}
	switch n {
	case 0: // Into the same array, forwards or backwards.
		text = number(text, int64(copy(s[i:], s[j:])))
	case 1:
		text = number(text, int64(copy(s[i:j+1], []int64{-1, -2, -3})))
	case 2: // The old elements are the source of the new ones.
		text = ints(text, append(s[:i], s[j:]...))
	case 3: // Without a capacity, so it copies.
		text = ints(text, append(s[:i:i], s[j:]...))
	case 4:
		clear(s[i : j+1])
	case 5:
		names := []string{"a", "bc", "def", "", "ghij", "k", "l", "m"}
		clear(names[i : j+1])
		more := append(names[:i:i], names[j:]...)
		copy(names[j:], names[i:])
		for _, name := range more {
			text = bytes(text, name)
		}
		for _, name := range names {
			text = bytes(text, name)
		}
	case 6:
		empties := make([]struct{}, i, j+i)
		more := append(empties, make([]struct{}, j)...)
		text = number(text, int64(len(more)))
		text = number(text, int64(copy(more, empties)))
		text = boolean(text, append([]struct{}(nil), empties...) == nil)
		clear(more)
	case 7:
		var none []int64
		text = boolean(text, append(none, s[i:i]...) == nil)
		text = boolean(text, append(none, none...) == nil)
		text = boolean(text, append(none, s[i]) == nil)
		text = boolean(text, append(s[:0], none...) == nil)
		text = number(text, int64(copy(none, s)))
		text = number(text, int64(copy(s, none)))
		clear(none)
		text = boolean(boolean(text, none != nil), s[i:i] != nil)
	case 8:
		raw := []byte("0123456789")
		text = number(text, int64(copy(raw[i:], "abcde"[:j%5])))
		text = bytes(text, string(append(raw[:j], "xyz"[i%3:]...)))
		text = bytes(text, string(raw))
	case 9:
		smalls := []small{{a: 1}, {a: 2, p: &s[i]}, {a: 3, b: true}}
		smalls = append(smalls, smalls...)
		smalls[1].p = &s[j]
		copy(smalls[2:], smalls[1:])
		for _, x := range smalls {
			text = number(text, int64(x.a))
			text = boolean(text, x.b)
			if x.p != nil {
				text = number(text, *x.p)
			}
		}
		// Go adds bytes behind a last field without a size.
		tails := [3]struct {
			a   int64
			end struct{}
		}{{a: i}, {a: j}, {a: i + j}}
		same := tails
		same[j%3].a++
		for k := range tails {
			text = number(number(text, tails[k].a), same[k].a)
		}
	case 10:
		var first *node
		for k := range i + 1 {
			first = &node{name: "abcdefgh"[:k], next: first, left: [2]int32{int32(k), int32(j)}}
		}
		for x := first; x != nil; x = x.next {
			text = bytes(text, x.name)
			text = number(text, int64(x.left[0]-x.left[1]))
		}
	case 11: // Slices share elements until one grows.
		a := list(s[:i])
		b := append(a, 100)
		c := append(a, 200)
		text = ints(text, b)
		text = ints(text, c)
	case 12: // A copy of an array does not change.
		a := [...]int64{1, 2, 3, 4, 5, 6, 7, 8}
		b := a
		p := &a
		p[i] = 50
		c := *p
		c[j] = 60
		text = ints(text, b[:])
		text = ints(text, a[:])
		text = ints(text, c[:])
		for k, x := range a {
			a[7-k] += x
		}
		text = ints(text, a[:])
	case 13:
		var fixed [5]int64
		text = number(text, int64(copy(fixed[i%5:], s[j:])))
		text = ints(text, fixed[:])
		clear(fixed[:i%5])
		text = ints(text, fixed[:])
	case 14:
		grid := make([][]int64, i)
		for k := range grid {
			grid[k] = append(grid[k], int64(k), j)
		}
		for _, row := range grid {
			text = ints(text, row)
		}
	}
	return out.set(ints(text, s))
}

// Stock Go checks the numbers in another order if the slice does not leave the
// function.
//
//go:noinline
func makeSlice[T any](length, capacity int64) []T {
	return make([]T, length, capacity)
}

// Make makes a slice with this length and capacity.
func Make(out *Text, n, length, capacity int64) int64 {
	var text []byte
	switch n {
	case 0:
		s := makeSlice[byte](length, capacity)
		text = number(number(text, int64(len(s))), int64(cap(s)))
	case 1:
		s := makeSlice[int64](length, length)
		text = number(number(text, int64(len(s))), int64(cap(s)))
		for _, x := range s {
			text = number(text, x)
		}
	case 2:
		s := makeSlice[struct{}](length, capacity)
		text = number(number(text, int64(len(s))), int64(cap(s)))
	case 3:
		s := make([]string, uint8(length), uint64(capacity)&0x80000000000000ff)
		text = number(number(text, int64(len(s))), int64(cap(s)))
	case 4:
		s := makeSlice[large](2, capacity)
		text = number(number(text, int64(len(s))), int64(cap(s)))
	case 5:
		var x large
		s := unsafe.Slice(&x, length)
		text = number(number(text, int64(len(s))), int64(cap(s)))
	case 6:
		s := unsafe.Slice((*int64)(nil), length)
		text = boolean(number(text, int64(len(s))), s == nil)
	case 7:
		var x byte
		text = number(text, int64(len(unsafe.String(&x, uint64(length)))))
	case 8:
		text = number(text, int64(len(unsafe.String(nil, length))))
	case 9:
		var x struct{}
		text = number(text, int64(len(unsafe.Slice(&x, length))))
	case 10:
		text = number(text, int64(len(unsafe.Slice((*struct{})(nil), length))))
	}
	return out.set(text)
}

func text(i int64) string {
	switch i {
	case 0:
		return ""
	case 1:
		return "a"
	case 2:
		return "text"
	case 3:
		return "tex"
	case 4:
		return "tey\x00"
	case 5:
		return "h\u00e9\u4e16\U0001f600"
	case 6: // Bytes that are no characters, and characters that are cut off.
		return "\x80a\xff\xc3\xc3\xa9\xe4\xb8a\xf0\x9f\x98"
	case 7: // A surrogate, a number that is too large, and two long forms.
		return "\xed\xa0\x80\xf4\x90\x80\x80\xc0\x80\xe0\x80\x80"
	case 8: // The first and last characters of each length.
		return "\x00\x7f\u0080\u07ff\u0800\ud7ff\ue000\uffff\U00010000\U0010ffff"
	case 9:
		return "a text that is longer than thirty-two bytes, and the same again"
	case 10:
		return "a text that is longer than thirty-two bytes, and the same agaim"
	}
	return "\xff"
}

type name string
type letter byte
type sign rune

var _ = name("")

// Strings joins, compares and takes apart two strings.
func Strings(out *Text, n, i, j int64) int64 {
	var result []byte
	x, y := text(i), text(j)
	switch n {
	case 0:
		result = bytes(result, x+y)
	case 1:
		z := x + "-" + y
		result = bytes(result, z+x+(y+z)+"")
		z += y
		result = bytes(result, z)
	case 2:
		result = boolean(result, x == y)
		result = boolean(result, x != y)
		result = boolean(result, x < y)
		result = boolean(result, x <= y)
		result = boolean(result, x > y)
		result = boolean(result, x >= y)
		result = boolean(result, name(x) == "text")
		result = boolean(result, x == "")
	case 3:
		for k, r := range x + y {
			result = number(result, int64(k))
			result = number(result, int64(r))
		}
		count := int64(0)
		for range y {
			count++
		}
		for k := range x {
			count += int64(k)
		}
		result = number(result, count)
	case 4:
		runes := []rune(x + y)
		for _, r := range runes {
			result = number(result, int64(r))
		}
		runes = append(runes, rune(j), -1, 0xd800, 0x110000)
		result = bytes(result, string(runes))
		result = bytes(result, string(runes[:i%2]))
	case 5:
		b := []byte(x)
		result = boolean(result, b == nil)
		b = append(b, y...)
		x = string(b)
		clear(b)
		result = bytes(result, x)
	case 6:
		signs := []sign(x)
		letters := []letter(y)
		result = number(result, int64(len(signs)))
		result = number(result, int64(len(letters)))
		result = bytes(result, string(signs))
		result = bytes(result, string(letters))
	case 7:
		result = bytes(result, min(x, y))
		result = bytes(result, max(x, y, "b"))
		result = bytes(result, min("b", x, y))
	case 8:
		all := ""
		for k := range i {
			all += y + string(rune('a'+k))
		}
		result = bytes(result, all)
	case 9:
		switch x {
		case "a", "b":
			result = number(result, 1)
		case "text":
			result = number(result, 2)
		case y:
			result = number(result, 3)
		}
	case 10:
		if len(x) > 1 {
			result = bytes(result, x[1:]+x[:1]+y[len(y):])
		}
	case 11:
		if len(y) > 0 {
			result = number(result, int64(*unsafe.StringData(y)))
			result = number(result, int64(*(*byte)(unsafe.Add(unsafe.Pointer(unsafe.StringData(y)), len(y)-1))))
			result = bytes(result, unsafe.String(unsafe.StringData(y), len(y)-1))
			b := []byte(y)
			b = unsafe.Slice(unsafe.SliceData(b), 1)
			result = number(result, int64(cap(b)))
			address := uintptr(unsafe.Pointer(&b[0]))
			result = number(result, int64(*(*byte)(unsafe.Pointer(address))))
		}
	}
	return out.set(result)
}

// Capacities are those of slices that conversions make.
func Capacities(out *Text, count int64) int64 {
	long := make([]byte, count)
	for i := range long {
		long[i] = 'x'
	}
	b, r := new([]byte), new([]rune)
	*b, *r = []byte(string(long)), []rune(string(long))
	return out.set(number(number(nil, int64(cap(*b))), int64(cap(*r))))
}

// Rune converts an integer.
func Rune(out *Text, x int64) int64 {
	text := bytes(nil, string(rune(x)))
	text = bytes(text, string(uint8(x)))
	return out.set(bytes(text, string(sign(x>>1))))
}

func bits(i int64) uint64 {
	switch i {
	case 0:
		return 0
	case 1:
		return 1 << 63
	case 2:
		return 0x3ff0000000000000
	case 3:
		return 0xbff0000000000000
	case 4:
		return 0x7ff0000000000000
	case 5:
		return 0xfff0000000000000
	case 6:
		return 0x7ff8000000000001
	}
	return 0x3fb999999999999a
}

// Extremes uses min and max.
func Extremes(out *Text, i, j, k int64) int64 {
	var text []byte
	a, b := bits(i), bits(j)
	x, y := *(*float64)(unsafe.Pointer(&a)), *(*float64)(unsafe.Pointer(&b))
	floats := []float64{min(x, y), max(x, y), min(x, y, 0.5), float64(max(float32(x), float32(y)))}
	for _, f := range floats {
		isNumber := f <= 0 || f > 0
		text = boolean(text, isNumber)
		text = boolean(text, 1/f < 0)
		if isNumber {
			text = number(text, int64(*(*uint64)(unsafe.Pointer(&f))))
		}
	}
	text = number(text, min(int64(a), int64(b), k))
	text = number(text, max(int64(a), int64(b), k))
	text = number(text, int64(min(a, b)))
	text = number(text, int64(max(a, b)))
	text = number(text, int64(max(int8(i-4), int8(k))))
	return out.set(number(text, int64(min(uint8(i-4), uint8(k)))))
}

type point struct{ x, y int32 }

type gaps struct {
	a int8
	b int64
	_ int32
	c bool
}

type mixed struct {
	name   string
	f      float64
	points [3]point
	names  [2]string
}

// Equal compares structs and arrays that differ in one place, or in none.
func Equal(out *Text, n, i int64) int64 {
	var text []byte
	put := i
	switch n {
	case 0:
		p, q := point{1, 2}, point{1, 2}
		if put == 1 {
			q.x++
		}
		if put == 2 {
			q.y++
		}
		text = boolean(boolean(text, p == q), p != q)
	case 1:
		p, q := new(gaps), new(gaps)
		// What is in the gaps does not count.
		*(*[24]byte)(unsafe.Pointer(p)) = [24]byte{1: 5, 7: 6, 16: 9, 21: 7}
		switch put {
		case 1:
			q.a++
		case 2:
			q.b++
		case 3:
			q.c = true
		}
		text = boolean(boolean(text, *p == *q), *p != *q)
	case 2:
		p := mixed{"a", 0, [3]point{{1, 2}, {3, 4}, {5, 6}}, [2]string{"b", "c"}}
		q := p
		q.name = string([]byte(q.name))
		switch put {
		case 1:
			q.name = "b"
		case 2:
			q.f = -q.f
		case 3:
			q.f /= q.f
		case 4:
			q.points[2].y++
		case 5:
			q.names[1] = "cc"
		}
		text = boolean(boolean(text, p == q), p != q)
		same := &q
		text = boolean(text, q == *same)
		text = boolean(text, p.points == q.points)
		text = boolean(text, p.names == q.names)
	case 3:
		var a, b [4]complex64
		b[i%4] = complex(0, float32(i/4))
		text = boolean(boolean(text, a == b), a != b)
	case 4:
		var a, b [0]string
		var c, d struct{}
		text = boolean(boolean(text, a == b), c != d)
	case 5:
		a, b := [2]bool{true, false}, [2]bool{i == 0, i == 1}
		text = boolean(boolean(text, a == b), a != b)
	case 6:
		p := &point{1, 2}
		a, b := [2]*point{p, nil}, [2]*point{&point{1, 2}, nil}
		if i == 1 {
			b[0] = p
		}
		text = boolean(boolean(text, a == b), a != b)
	}
	return out.set(text)
}

// End gives the distance from the start of an object to the address in a
// slice of it. An address behind the object would keep the next one alive.
func End(out *Text, n, i, j int64) int64 {
	array := new([8]int64)
	words := new([4]string)
	str := string(append([]byte(nil), "01234567"...))
	start, size := uintptr(unsafe.Pointer(array)), unsafe.Sizeof(*array)
	var at uintptr
	switch n {
	case 0:
		at = uintptr(unsafe.Pointer(unsafe.SliceData(array[i:])))
	case 1:
		at = uintptr(unsafe.Pointer(unsafe.SliceData(array[i:][:0:j])))
	case 2:
		s := array[:]
		at = uintptr(unsafe.Pointer(unsafe.SliceData(s[i:i:i])))
	case 3:
		s := array[:i]
		at = uintptr(unsafe.Pointer(unsafe.SliceData(append(s[i:], s[i:]...))))
	case 4:
		s := array[:i:i]
		at = uintptr(unsafe.Pointer((*[0]int64)(s[i:])))
	case 5:
		start = uintptr(unsafe.Pointer(words))
		at = uintptr(unsafe.Pointer(unsafe.SliceData(words[i/2:])))
	case 6:
		start, size = uintptr(unsafe.Pointer(unsafe.StringData(str))), 8
		at = uintptr(unsafe.Pointer(unsafe.StringData(str[i:])))
	case 7:
		start, size = uintptr(unsafe.Pointer(unsafe.StringData(str))), 8
		at = uintptr(unsafe.Pointer(unsafe.StringData(str[i:] + str[:0])))
	}
	if at == 0 {
		// An empty string can also have no address.
		at = start
	}
	if at-start >= size {
		return out.set([]byte("behind the object"))
	}
	return out.set(number(nil, int64(at-start)))
}

type table struct {
	name  string
	cells [6000]int32
	last  *int64
}

type grid [5][5]int64

//go:noinline
func filled(seed int32) (t table) {
	t.name = "table"
	for i := range t.cells {
		t.cells[i] = seed + int32(i)
	}
	return t
}

// The large values are in memory, and the other results in registers.
//
//go:noinline
func exchange(a table, n int64, b grid, c table) (table, int64, table, string, grid) {
	n += int64(a.cells[n])
	a.cells[0] = -1
	b[1][n%5] = 7
	return c, n, a, b2s(c.last == nil), b
}

func b2s(x bool) string {
	if x {
		return "yes"
	}
	return "no"
}

func sumTable(t table) (sum int64) {
	for _, x := range t.cells {
		sum = sum*3 + int64(x)
	}
	return sum + int64(len(t.name))
}

func sumGrid(g grid) (sum int64) {
	for _, row := range g {
		for _, x := range row {
			sum = sum*3 + x
		}
	}
	return sum
}

// Large passes, returns, swaps and compares values with many parts.
func Large(out *Text, n, i int64) int64 {
	var text []byte
	switch n {
	case 0:
		a, b := filled(int32(i)), filled(1)
		last := i
		a.last = &last
		var g grid
		for k := range i {
			g[k%5][k%3] = k
		}
		c, m, d, s, h := exchange(a, i, g, b)
		text = append(text, s...)
		for _, x := range []int64{sumTable(a), sumTable(b), sumTable(c), sumTable(d), sumGrid(g), sumGrid(h), m, *d.last} {
			text = number(text, x)
		}
		text = boolean(text, a == d)
		text = boolean(text, b == c)
		text = boolean(text, g == h)
	case 1: // The values change places, and one is still in use behind the loop.
		var x, y, z grid
		for k := range 25 {
			x[k/5][k%5], y[k/5][k%5], z[k/5][k%5] = int64(k), int64(k*k), int64(-k)
		}
		before := x
		for k := range i {
			before = x
			x, y, z = y, z, x
			x[k%5][0]++
		}
		for _, g := range []grid{before, x, y, z} {
			text = number(text, sumGrid(g))
		}
	case 2:
		var rows [7]grid
		p := &rows[i%7]
		p[1] = [5]int64{1, 2, 3, 4, 5}
		row := p[1]
		p[1][2] = i
		whole := rows
		p[2] = row
		rows[(i+1)%7] = *p
		text = number(text, row[2])
		for k := range rows {
			text = number(text, sumGrid(rows[k]))
			text = number(text, sumGrid(whole[k]))
			text = boolean(text, rows[k] == whole[k])
		}
	case 3:
		s := []table{filled(3)}
		s = append(s, s[0], filled(int32(i)))
		s[0].cells[i] = 100
		x := s[1]
		s[1] = s[0]
		clear(s[2:])
		text = number(text, sumTable(x))
		for _, t := range s {
			text = number(text, sumTable(t))
		}
		text = boolean(text, s[2] == table{})
	case 4: // So many elements, but without a size.
		var a, b [1 << 40]struct{}
		c := a
		a[i] = struct{}{}
		text = boolean(text, a == b)
		text = number(text, int64(len(c)))
	case 5:
		var last grid
		var g grid
		for k := range i + 1 {
			if k%2 == 0 {
				last = g
				g = grid{0: {k, 1}, 4: {4: k}}
			} else if k%3 == 0 {
				g, last = last, g
			}
			g[2][2] += k
		}
		text = number(text, sumGrid(g))
		text = number(text, sumGrid(last))
	}
	return out.set(text)
}

// Counts gives the number of references that it copies in the last byte. main.zig
// checks that zgo counts no others, such as those that only change their places.
func Counts(n, i int64) int64 {
	list := make([]*int64, i)
	for k := range list {
		list[k] = new(int64)
		*list[k] = i - int64(k)
	}
	var other []*int64
	var copied int64
	switch n {
	case 0: // Moves the elements to larger arrays, and new ones to them.
		for range i + 1 {
			list = append(list, new(int64))
		}
		list = append(list, new(int64), nil, new(int64))
	case 1: // Two arrays have them then. The slice is a reference too.
		other = list
		list = append(list, nil)
		copied = i + min(1, i) // Nothing counts without elements.
	case 2:
		other = make([]*int64, i)
		copied = int64(copy(other, list))
	case 3:
		copied = int64(copy(list[min(1, i):], list))
	case 4:
		copied = int64(copy(list, list[min(1, i):]))
	case 5: // Each to its own place.
		copy(list, list)
		clear(list[i/2:])
	case 6:
		for k := 1; k < len(list); k++ {
			for j := k; j > 0 && *list[j] < *list[j-1]; j-- {
				list[j], list[j-1] = list[j-1], list[j]
			}
		}
	case 7:
		last := len(list) - 1
		for k := range len(list) / 2 {
			first := list[k]
			list[k] = list[last-k]
			list[last-k] = first
		}
	case 8:
		pairs := make([]struct {
			text  string
			value *int64
		}, i+2)
		pairs[i].text = "last"
		pairs[0], pairs[i] = pairs[i], pairs[0]
		pairs[0].value, pairs[i+1].value = pairs[i+1].value, pairs[0].value
		if pairs[0].text != "last" {
			copied = 255
		}
	case 9: // A channel gets them and gives them away.
		c := make(chan *int64, i+1)
		for k := range i + 1 {
			p := new(int64)
			*p = k
			c <- p
		}
		for range i {
			list = append(list, <-c)
		}
	}
	return (sumPointers(list)*31+sumPointers(other))<<8 | copied
}

func sumPointers(list []*int64) int64 {
	sum := int64(len(list))
	for _, p := range list {
		if p != nil {
			sum = sum*3 + *p
		}
	}
	return sum
}
