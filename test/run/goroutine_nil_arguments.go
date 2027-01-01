// exit: 2

// Otherwise the new goroutine fails.
package main

var none func(int)

func main() {
	defer println("deferred")
	go none(1)
	println("after")
	select {}
}
