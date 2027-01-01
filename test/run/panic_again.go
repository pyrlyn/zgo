// exit: 2
// stderr

// A panic with the recovered value of another one.
package main

func a() {
	defer func() { r := recover(); panic(r) }()
	panic("same")
}
func main() { a() }
