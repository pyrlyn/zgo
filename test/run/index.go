// exit: 2

// A failed check ends the program with code 2. Its stderr has the stack in
// stock Go, so it is not compared.
package main

var values = []int{1, 2, 3}

//go:noinline
func at(i int) int { return values[i] }

func main() {
	if at(0)+at(2) != 4 {
		return
	}
	println(at(len(values)))
}
