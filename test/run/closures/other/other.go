// Package other uses function values that the main package has too.
package other

func Double(n int) int { return n * 2 }

func Each(ns []int, f func(int) int) {
	for i := range ns {
		ns[i] = f(ns[i])
	}
}

func Twice(ns []int) { Each(ns, Double) }
