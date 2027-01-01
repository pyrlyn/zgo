// exit: 2

// Otherwise the new goroutine fails. Stock Go calls the value in a wrapper, which its stack trace has.
package main

var none func(int)

func main() {
	defer println("deferred")
	go none(1)
	println("after")
	select {}
}
