// stderr

// Maps with many types of keys and elements, and loops over maps that change.
package main

type node struct {
	name string
	next *node
}

type key struct {
	small int8
	text  string
	any   any
}

type large struct {
	words [40]int
	text  string
}

func number(n int) string {
	if n < 10 {
		return string(rune('0' + n))
	}
	return number(n/10) + string(rune('0'+n%10))
}

func basics() {
	var none map[string]int
	println(none == nil, len(none), none["a"])
	delete(none, "a")
	clear(none)
	for range none {
		println("never")
	}
	m := map[string]int{"a": 1, "b": 2}
	m["a"]++
	m["c"] += 5
	v, ok := m["c"]
	w, no := m["d"]
	println(len(m), m["a"], m["b"], v, ok, w, no)
	delete(m, "a")
	delete(m, "a")
	_, ok = m["a"]
	println(len(m), ok)
	clear(m)
	println(len(m), m["b"])
	m["z"] = 1
	println(len(m), len(make(map[int]int, -1+len(m))), len(make(map[int]int, 1000)))
}

func keys() {
	small := map[int8]string{}
	for i := range 256 {
		small[int8(i)] += number(i)
	}
	println(len(small), small[-1], small[127])

	flags := map[bool]int{true: 1}
	flags[false]--
	println(flags[true], flags[false])

	zero := 0.0
	floats := map[float64]int{zero: 1}
	floats[-zero] = 2
	for k, v := range floats {
		println(len(floats), 1/k < 0, v)
	}
	nan := (zero + 1) / zero * zero
	for i := range 20 {
		floats[nan] = i
	}
	sum := 0
	for k, v := range floats {
		if k != 0 { // All but the first one are not a number.
			sum += v
		}
	}
	_, ok := floats[nan]
	delete(floats, nan)
	println(len(floats), sum, ok)
	clear(floats)
	println(len(floats))

	structs := map[key]*node{}
	for i := range 100 {
		structs[key{int8(i), number(i), i}] = &node{name: number(i)}
		structs[key{int8(i), number(i), number(i)}] = &node{name: "t" + number(i)}
	}
	println(len(structs), structs[key{7, "7", 7}].name, structs[key{7, "7", "7"}].name, structs[key{7, "7", 7.0}] == nil)

	arrays := map[[2]string]int{{"a", "b"}: 1, {"ab", ""}: 2}
	println(arrays[[2]string{"a", "b"}], arrays[[2]string{"ab", ""}], arrays[[2]string{"", "ab"}])

	a, b := &node{name: "a"}, &node{name: "b"}
	pointers := map[*node]*node{a: b, b: nil}
	println(pointers[a].name, pointers[b] == nil, len(pointers))
	c := make(chan int)
	channels := map[chan int]bool{c: true}
	println(channels[c], channels[nil])

	anys := map[any]int{nil: 1, 1: 2, int8(1): 3, "1": 4, 1.0: 5, a: 6, key{text: "x"}: 7, [1]any{1}: 8}
	println(anys[nil], anys[1], anys[int8(1)], anys["1"], anys[1.0], anys[a], anys[b], anys[key{text: "x"}], anys[[1]any{1}])
	set := map[struct{}]struct{}{}
	set[struct{}{}] = struct{}{}
	set[struct{}{}] = struct{}{}
	println(len(set))
}

// The last use of a map is a write, or an entry of a loop.
func last() (name string) {
	map[string]*node{"a": nil}["a"] = &node{}
	m := map[[3]bool]string{{true}: number(1)}
	m[[3]bool{false, true}] = number(2)
	for _, v := range map[int]*node{1: {name: number(77)}} {
		name = v.name
		break
	}
	return name
}

func elements() {
	lists := map[int][]string{}
	for i := range 1000 {
		lists[i%10] = append(lists[i%10], number(i))
	}
	println(len(lists), len(lists[3]), lists[3][99])

	nested := map[string]map[string]int{}
	for i := range 100 {
		first := number(i / 10)
		if nested[first] == nil {
			nested[first] = map[string]int{}
		}
		nested[first][number(i)] = i
	}
	println(len(nested), len(nested["4"]), nested["4"]["42"], nested["x"]["42"])

	big := map[[20]string]large{}
	for i := range 50 {
		var k [20]string
		k[19] = number(i)
		v := large{text: number(i) + "!"}
		v.words[39] = i
		big[k] = v
	}
	var k [20]string
	k[19] = "33"
	v, ok := big[k]
	k[0] = "no"
	w, no := big[k]
	println(len(big), v.text, v.words[39], ok, w.text == "", w.words[39], no)

	functions := map[string]func(int) int{"double": func(x int) int { return 2 * x }}
	by := 3
	functions["times"] = func(x int) int { return by * x }
	println(functions["double"](4), functions["times"](4), functions["none"] == nil)

	// What a map had stays as long as something has it.
	old := map[int]*node{1: {name: "old"}}
	n := old[1]
	old[1] = &node{name: "new", next: n}
	println(n.name, old[1].name, old[1].next.name)
	delete(old, 1)
	old = nil
	println(n.name)
}

func loops() {
	m := map[int]string{}
	for i := range 1000 {
		m[i] = number(i)
	}
	// Each of those that stay comes once, whatever happens to the others.
	seen := map[int]int{}
	for k, v := range m {
		if v != number(k) {
			println("wrong", k, v)
		}
		seen[k]++
		if k < 1000 {
			if k%2 == 1 {
				delete(m, k)
			}
			m[k+1000] = number(k + 1000)
		}
	}
	old, twice := 0, 0
	for k, n := range seen {
		if k < 1000 {
			old++
		}
		if n != 1 {
			twice++
		}
	}
	println(len(m), old, twice)

	// Deleted entries do not come.
	for k := range m {
		for other := range m {
			if other != k {
				delete(m, other)
			}
		}
	}
	println(len(m))

	// A loop can end early, and another one can be inside.
	for i := range 100 {
		m[i] = number(i)
	}
	pairs := 0
	for a := range m {
		for b := range m {
			if a == b {
				pairs++
				break
			}
		}
	}
	println(pairs == len(m))
	count := 0
	for range m {
		count++
		clear(m)
	}
	println(count, len(m))

	// The order changes. Not every entry has to be the first one of some loop.
	for i := range 8 {
		m[i] = ""
	}
	first := map[int]bool{}
	for range 1000 {
		for k := range m {
			first[k] = true
			break
		}
	}
	println(len(first) > 1)
	var k int
	var v string
	for k, v = range map[int]string{5: "five"} {
	}
	println(k, v)
}

// The same numbers in each program.
type random uint32

func (r *random) next(n int) int {
	*r ^= *r << 13
	*r ^= *r >> 17
	*r ^= *r << 5
	return int(*r) % n
}

// The result depends on each operation, and not on the order of a loop.
func operations(seed random, keys int) {
	r := &seed
	m := map[string]*node{}
	sum := uint32(0)
	for i := range 20000 {
		k := number(r.next(keys))
		switch what := r.next(100); {
		case what < 45:
			m[k] = &node{name: number(i), next: m[k]}
			if m[k].next != nil {
				m[k].next.next = nil
			}
		case what < 75:
			delete(m, k)
		case what < 99 || r.next(20) != 0:
			if n, ok := m[k]; ok {
				sum = sum*31 + uint32(len(n.name)) + uint32(n.name[0])
			}
		default:
			total := uint32(0)
			for k, n := range m {
				total += uint32(len(k)) * uint32(n.name[len(n.name)-1])
			}
			sum = sum*31 + total
			if r.next(4) == 0 {
				clear(m)
			}
		}
		sum = sum*31 + uint32(len(m))
	}
	println(keys, len(m), sum)
}

func main() {
	basics()
	keys()
	elements()
	println(last())
	loops()
	for i, keys := range []int{1, 5, 9, 30, 200, 3000} {
		operations(random(i+1), keys)
	}
}
