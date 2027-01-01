// stderr

// Sorting slices of any type, for which package sort needs reflection.
package main

import "sort"

type s24 struct {
	s string
	n int
}
type s40 struct {
	a, b, c, d int
	p          *int
}
type z struct{}

func try(name string, f func()) {
	defer func() {
		if r := recover(); r != nil {
			if e, ok := r.(error); ok {
				println(name, "panic", e.Error())
			} else {
				println(name, "panic", r.(string))
			}
		}
	}()
	f()
}

func perm(n int) []int {
	p := make([]int, n)
	x := uint32(7)
	for i := range p {
		x = x*1664525 + 1013904223
		p[i] = int(x>>8) % 1000
	}
	return p
}

func check[T any](name string, make func(int) T, key func(T) int) {
	var all []T
	for _, p := range perm(300) {
		all = append(all, make(p))
	}
	sort.Slice(all, func(i, j int) bool { return key(all[i]) < key(all[j]) })
	h := 0
	for i := range all {
		if i > 0 && key(all[i-1]) > key(all[i]) {
			println(name, "wrong at", i)
		}
		h = h*31 + key(all[i])
	}
	println(name, h, sort.SliceIsSorted(all, func(i, j int) bool { return key(all[i]) < key(all[j]) }))
}

func main() {
	check("bool-ish", func(n int) uint8 { return uint8(n) }, func(v uint8) int { return int(v) })
	check("int16", func(n int) int16 { return int16(n) }, func(v int16) int { return int(v) })
	check("int32", func(n int) int32 { return int32(n) }, func(v int32) int { return int(v) })
	check("int", func(n int) int { return n }, func(v int) int { return v })
	check("float", func(n int) float64 { return float64(n) / 2 }, func(v float64) int { return int(v * 2) })
	check("pointer", func(n int) *int { return &n }, func(v *int) int { return *v })
	check("string", func(n int) string { return string(rune(n + 50)) }, func(v string) int { return int([]rune(v)[0]) })
	check("any", func(n int) any { return n }, func(v any) int { return v.(int) })
	check("slice", func(n int) []int { return []int{n} }, func(v []int) int { return v[0] })
	check("s24", func(n int) s24 { return s24{string(rune(n + 50)), n} }, func(v s24) int { return v.n })
	check("s40", func(n int) s40 { return s40{n, 1, 2, 3, &n} }, func(v s40) int { return *v.p })
	check("[3]byte", func(n int) [3]byte { return [3]byte{1, byte(n), 2} }, func(v [3]byte) int { return int(v[1]) })
	try("empty struct", func() { sort.Slice(make([]z, 9), func(i, j int) bool { return i < j }) })
	try("nil", func() { sort.Slice([]int(nil), nil) })
	try("no slice", func() { sort.Slice(4, nil) })
	try("no value", func() { sort.Slice(nil, nil) })
	st := []s24{{"b", 1}, {"a", 2}, {"b", 0}, {"a", 1}}
	sort.SliceStable(st, func(i, j int) bool { return st[i].s < st[j].s })
	for _, x := range st {
		println(x.s, x.n)
	}
	words := sort.StringSlice{"z", "b", "k"}
	sort.Sort(sort.Reverse(words))
	println(words[0], words[1], words[2], sort.SearchInts([]int{1, 3, 5}, 4))
	i, ok := sort.Find(3, func(i int) int { return 1 - i })
	println(i, ok)
}
