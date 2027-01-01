// Reads slices of pointers, strings and slices.
package main

type point struct{ x, y int }

func points(n int) []*point {
	var all []*point
	for i := range n {
		all = append(all, &point{i, 2 * i})
	}
	return all
}

func sum(all []*point) int {
	sum := 0
	for _, p := range all {
		sum += p.x + p.y
	}
	return sum
}

func highest(all []*point) *point {
	var best *point
	for _, p := range all {
		if best == nil || p.y > best.y {
			best = p
		}
	}
	return best
}

func move(all []*point, by int) {
	for _, p := range all {
		p.add(by)
	}
}

//go:noinline
func (p *point) add(by int) {
	p.x += by
	p.y -= by
}

func letters(words []string) int {
	n := 0
	for _, word := range words {
		n += len(word)
	}
	return n
}

func multiply(a, b [][]float64) [][]float64 {
	c := make([][]float64, len(a))
	for i := range a {
		c[i] = make([]float64, len(b[0]))
		for j := range b[0] {
			for k := range b {
				c[i][j] += a[i][k] * b[k][j]
			}
		}
	}
	return c
}

func main() {
	all := points(1000)
	move(all, 3)
	m := [][]float64{{1, 2, 3}, {4, 5, 6}, {7, 8, 9}}
	for range 4 {
		m = multiply(m, m)
	}
	println(sum(all), highest(all).x, letters([]string{"a", "bc", "def"}), m[1][1])
}
