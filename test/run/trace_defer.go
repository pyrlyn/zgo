// exit: 2
// stderr

// A deferred call that panics: the function that runs it is at its return.
package main

var none []int

//go:noinline
func show(i int) { println(none[i]) }

func early(n int) (r int) {
	defer show(n)
	if n > 5 {
		println("early")
		return 1
	}
	println("late")
	return 2
}

func atEnd() {
	defer func() {
		println(early(7))
	}()
	println("at end")
}

func main() {
	defer atEnd()
	println("main")
}
