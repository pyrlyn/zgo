// What maps cost. measure.sh sets the constants and measures it.
package main

const workload = 0
const rounds = 1

type node struct{ v int }

func text(n int) string {
	b := [12]byte{'k', 'e', 'y', '-'}
	i := 4
	for ; i < 12; i++ {
		b[i] = byte('a' + n%16)
		n /= 16
	}
	return string(b[:])
}

func ints(n int) map[int]int {
	m := make(map[int]int)
	for i := range n {
		m[i*7919] = i
	}
	return m
}

func hit(n int) int {
	m := ints(n)
	s := 0
	for r := range rounds {
		s += m[r*31%n*7919]
	}
	return s
}

func miss(n int) int {
	m := ints(n)
	s := 0
	for r := range rounds {
		s += m[r*31%n*7919+1]
	}
	return s
}

func stringHit(n int) int {
	m := map[string]int{}
	keys := make([]string, n)
	for i := range n {
		keys[i] = text(i)
		m[text(i)] = i
	}
	s := 0
	for r := range rounds {
		s += m[keys[r*31%n]]
	}
	return s
}

func insert(n int) int {
	s := 0
	for range rounds / n {
		s += len(ints(n))
	}
	return s
}

func insertHint(n int) int {
	s := 0
	for range rounds / n {
		m := make(map[int]int, n)
		for i := range n {
			m[i*7919] = i
		}
		s += len(m)
	}
	return s
}

func update(n int) int {
	m := ints(n)
	for r := range rounds {
		m[r*31%n*7919]++
	}
	return m[0]
}

func churn(n int) int {
	m := ints(n)
	for r := range rounds {
		delete(m, r*7919)
		m[(r+n)*7919] = r
	}
	return len(m)
}

func loop(n int) int {
	m := ints(n)
	s := 0
	for range rounds / n {
		for k, v := range m {
			s += k ^ v
		}
	}
	return s
}

func pointers(n int) int {
	m := map[int]*node{}
	for r := range rounds {
		m[r*31%n] = &node{r}
	}
	return m[0].v
}

func main() {
	s := 0
	switch workload {
	case 0:
		s = hit(8)
	case 1:
		s = hit(1000)
	case 2:
		s = hit(1000000)
	case 3:
		s = miss(1000)
	case 4:
		s = stringHit(1000)
	case 5:
		s = insert(1000)
	case 6:
		s = insert(1000000)
	case 7:
		s = insertHint(1000)
	case 8:
		s = update(1000)
	case 9:
		s = churn(1000)
	case 10:
		s = pointers(1000)
	case 11:
		s = loop(8)
	case 12:
		s = loop(1000)
	case 13:
		s = loop(1000000)
	}
	println(s)
}
