// exit: 2
// stderr

package main

var ended [3]bool

func wait(depth int) {
	if depth > 0 {
		wait(depth - 1)
		return
	}
	select {}
}

func main() {
	defer println("deferred")
	for i := range ended {
		go func() { ended[i] = true }()
	}
	for !(ended[0] && ended[1] && ended[2]) {
	}
	println("waiting")
	wait(2)
}
