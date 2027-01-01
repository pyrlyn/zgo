// exit: 2
// stderr

// A panic in any goroutine ends the program.
package main

type list struct{ items []int }

//go:noinline
func (l *list) at(i int) int { return l.items[i] }

func inner(l *list) {
	println(l.at(1))
	println(l.at(2))
}

func outer() {
	l := &list{[]int{5, 6}}
	go inner(l)
	select {}
}

func main() {
	go outer()
	select {}
}
