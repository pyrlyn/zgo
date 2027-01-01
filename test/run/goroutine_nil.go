// exit: 2
// stderr

// Such a call without arguments and results fails before there is a goroutine.
package main

var none func()

func main() {
	defer println("deferred")
	go none()
	println("after")
}
